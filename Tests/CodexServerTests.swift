import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import SwarmBar

// MARK: - The shell line a request carries

/// Codex joins a command's argument list into one shell line. What a person
/// was shown is only the last word of it, so the line has to come apart
/// exactly, or not at all.
struct CodexShellLineTests {
    private func script(_ line: String) -> String? {
        CodexServer.script(of: line).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test(arguments: [
        ("/bin/zsh -lc 'echo hi'", "echo hi"),
        ("/bin/bash -lc ls", "ls"),
        ("/bin/sh -c 'echo hi'", "echo hi"),
        ("/usr/bin/bash -lc \"it's\"", "it's"),
        ("/bin/zsh -lc 'a'\"'\"'b'", "a'b"),
        ("/bin/zsh -lc ''", ""),
        ("/bin/zsh -lc '   '", "   "),
        ("/bin/zsh -lc \"say \\\"\\$HOME\\\" \\\\ \\`x\\`\"", "say \"$HOME\" \\ `x`"),
        ("/bin/zsh -lc \"a\\b\"", "a\\b"),
        ("/bin/zsh -lc 'cat <<EOF\nfirst\n\n\tthird\nEOF'", "cat <<EOF\nfirst\n\n\tthird\nEOF"),
        ("/bin/zsh -lc 'echo one\r\necho two\r\n'", "echo one\r\necho two\r\n"),
        ("/bin/zsh -lc 'echo caf\u{e9} \u{6f22}\u{5b57}'", "echo caf\u{e9} \u{6f22}\u{5b57}"),
        ("/bin/zsh -lc 'echo a # note'", "echo a # note"),
    ])
    func theCommandComesOutExactly(line: String, expected: String) {
        // Bytes, because Swift calls two spellings of one letter equal.
        #expect(CodexServer.script(of: line) == Array(expected.utf8))
    }

    @Test(arguments: [
        "/usr/bin/python3 -c 'echo hi'",
        "/private/tmp/work/bash -lc 'echo hi'",
        "/opt/tools/bin/zsh -lc 'echo hi'",
        "zsh -lc 'echo hi'",
        "/bin/zsh -lc 'echo hi' rm",
        "/bin/zsh -lc",
        "/bin/zsh -ic 'echo hi'",
        "/bin/zsh 'echo hi'",
        "/bin/zsh -lc 'echo hi",
        "/bin/zsh -lc \"echo hi",
        "/bin/zsh -lc \"echo hi\\",
        "/bin/zsh -lc echo\\",
        "<command included NUL byte>",
        "echo hi",
        "",
    ])
    func anythingElseIsNotRead(line: String) {
        #expect(script(line) == nil)
    }

    /// Any argument list, quoted any way a shell allows, comes back as it
    /// went in.
    @Test func everyQuotingComesApart() throws {
        var dice = Dice(state: 20_261_223)
        let letters = Array("abc XYZ019-_/.=:'\"\\$`&|;(){}[]<>*?~#%!^,\t\n\r\u{e9}\u{301}\u{37e}\u{212a}\u{6f22}\u{1f680}".unicodeScalars)
        for _ in 0..<3000 {
            let argv = (0..<Int.random(in: 1...5, using: &dice)).map { _ in
                (0..<Int.random(in: 0...12, using: &dice)).map { _ in letters.randomElement(using: &dice)! }
            }
            let line = argv.map { quoted($0, &dice) }.joined(separator: " ")
            let expected = argv.map { word in Array(String(String.UnicodeScalarView(word)).utf8) }
            try #require(CodexServer.words(line) == expected, "\(line.debugDescription)")
        }
    }

    /// One word, each stretch of it quoted in a way picked at random.
    private func quoted(_ word: [Unicode.Scalar], _ dice: inout Dice) -> String {
        guard !word.isEmpty else { return Bool.random(using: &dice) ? "''" : "\"\"" }
        let plain = Set("abcXYZ019-_/.=:,%\r\u{e9}\u{301}\u{37e}\u{212a}\u{6f22}\u{1f680}".unicodeScalars)
        var out = "", rest = word[...]
        while !rest.isEmpty {
            let piece = rest.prefix(Int.random(in: 1...4, using: &dice))
            rest = rest.dropFirst(piece.count)
            var text = ""
            text.unicodeScalars.append(contentsOf: piece)
            switch Int.random(in: 0..<4, using: &dice) {
            case 0 where piece.allSatisfy(plain.contains):
                out += text
            case 1 where !piece.contains("'"):
                out += "'" + text + "'"
            case 2 where !piece.contains("\n"):
                for scalar in piece { out += "\\"; out.unicodeScalars.append(scalar) }
            default:
                out += "\""
                for scalar in piece {
                    if "$`\"\\".unicodeScalars.contains(scalar) { out += "\\" }
                    out.unicodeScalars.append(scalar)
                }
                out += "\""
            }
        }
        return out
    }

    /// The length of a command is the model's to choose. A splitter that
    /// copied its word for every byte would take hours over this one.
    @Test func aVeryLongCommandIsSplitInOnePass() {
        let long = String(repeating: "a", count: 3 << 20)
        let started = ContinuousClock.now
        #expect(CodexServer.script(of: "/bin/zsh -lc " + long)?.count == 3 << 20)
        #expect(CodexServer.script(of: "/bin/zsh -lc \"" + long + "\"")?.count == 3 << 20)
        #expect(ContinuousClock.now - started < .seconds(30))
    }
}

/// The same numbers every run.
private struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Frames and the handshake

/// A frame as a server writes it, or as one should not.
private func serverFrame(
    _ code: UInt8, _ payload: [UInt8], last: Bool = true, reserved: UInt8 = 0, masked: Bool = false
) -> [UInt8] {
    let size = payload.count, bit: UInt8 = masked ? 0x80 : 0
    var out: [UInt8] = [(last ? 0x80 : 0) | reserved | code]
    if size < 126 {
        out.append(bit | UInt8(size))
    } else if size < 65536 {
        out += [bit | 126, UInt8(size >> 8), UInt8(size & 255)]
    } else {
        out.append(bit | 127)
        out += (0..<8).reversed().map { UInt8((size >> ($0 * 8)) & 255) }
    }
    return out + (masked ? [0, 0, 0, 0] : []) + payload
}

struct CodexFramesTests {
    typealias Frames = CodexServer.Frames

    private func events(_ bytes: [UInt8], limit: Int = 1 << 20, piece: Int = .max) throws -> [Frames.Event] {
        var frames = Frames(limit: limit), out: [Frames.Event] = [], rest = bytes[...]
        while !rest.isEmpty {
            frames.append(rest.prefix(piece))
            rest = rest.dropFirst(piece)
            while let event = try frames.next() { out.append(event) }
        }
        return out
    }

    /// However the bytes arrive, the same messages come out.
    @Test(arguments: [1, 2, 3, 7, 4096, Int.max])
    func messagesSurviveAnySplit(piece: Int) throws {
        let sizes = [0, 1, 125, 126, 127, 65535, 65536]
        let bodies = sizes.map { size in (0..<size).map { UInt8(truncatingIfNeeded: $0) } }
        var bytes: [UInt8] = []
        for body in bodies { bytes += serverFrame(1, body) }
        #expect(try events(bytes, piece: piece) == bodies.map { .text($0) })
    }

    @Test(arguments: [1, 5, Int.max])
    func aMessageInPiecesIsOneMessage(piece: Int) throws {
        let bytes = serverFrame(9, Array("one".utf8))
            + serverFrame(1, Array("ab".utf8), last: false) + serverFrame(9, Array("two".utf8))
            + serverFrame(0, Array("cd".utf8), last: false) + serverFrame(10, []) + serverFrame(0, Array("ef".utf8))
            + serverFrame(8, [0x03, 0xE8])
        #expect(try events(bytes, piece: piece)
            == [.ping(Array("one".utf8)), .ping(Array("two".utf8)), .text(Array("abcdef".utf8)), .close])
    }

    static let wrong: [(String, [UInt8])] = [
        ("masked", serverFrame(1, [0x7B, 0x7D], masked: true)),
        ("a reserved bit", serverFrame(1, [0x7B, 0x7D], reserved: 0x40)),
        ("binary", serverFrame(2, [0x7B, 0x7D])),
        ("a code nobody uses", serverFrame(3, [])),
        ("a control code nobody uses", serverFrame(11, [])),
        ("a continuation of nothing", serverFrame(0, [0x7B])),
        ("text inside an unfinished text", serverFrame(1, [0x7B], last: false) + serverFrame(1, [0x7D])),
        ("a ping in pieces", serverFrame(9, [], last: false)),
        ("a long ping", serverFrame(9, [UInt8](repeating: 0, count: 126))),
    ]

    @Test(arguments: wrong)
    func framesTheServerWouldNotSendStopIt(name: String, bytes: [UInt8]) {
        #expect(throws: Frames.Fault.malformed, "\(name)") { _ = try events(bytes) }
        #expect(throws: Frames.Fault.malformed, "\(name)") { _ = try events(bytes, piece: 1) }
    }

    /// The announced size is judged, not waited for or made room for.
    @Test func aMessageTooLargeIsRefusedFromItsHeader() {
        func announcing(_ size: UInt64) -> [UInt8] {
            [0x81, 0x7F] + (0..<8).reversed().map { UInt8((size >> ($0 * 8)) & 255) }
        }
        for size in [UInt64(1) << 40, 1 << 63, .max, 101] {
            #expect(throws: Frames.Fault.tooLarge, "\(size)") { _ = try events(announcing(size), limit: 100) }
        }
        // The limit is on the message, however many pieces it comes in.
        let piece = [UInt8](repeating: 0x20, count: 60)
        #expect(throws: Frames.Fault.tooLarge) {
            _ = try events(serverFrame(1, piece, last: false) + serverFrame(0, piece), limit: 100)
        }
    }

    /// A client must mask what it sends, and the three size forms are read
    /// back by the far side.
    @Test(arguments: [0, 1, 125, 126, 65535, 65536])
    func whatIsSentIsMasked(size: Int) throws {
        let body = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let sent = Frames.masked(1, body)
        try #require(sent.count >= 6)
        #expect(sent[0] == 0x81)
        #expect(sent[1] & 0x80 == 0x80)
        let head = size < 126 ? 2 : size < 65536 ? 4 : 10
        #expect(sent.count == head + 4 + size)
        let mask = sent[head..<head + 4]
        #expect(sent[(head + 4)...].enumerated().map { $1 ^ mask[head + $0 % 4] } == body)
    }

    /// The key and proof are the protocol's own published example.
    @Test func onlyAProvenUpgradeCounts() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==", proof = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        func accepted(_ head: String) -> Bool { CodexServer.accepts(Array(head.utf8), key: key) }
        #expect(accepted("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nsec-websocket-accept: \(proof)"))
        #expect(accepted("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept:\(proof)\r\nx-other: 1"))
        #expect(!accepted("HTTP/1.1 200 OK\r\nsec-websocket-accept: \(proof)"))
        #expect(!accepted("HTTP/1.1 1010 Odd\r\nsec-websocket-accept: \(proof)"))
        #expect(!accepted("HTTP/1.0 101 Switching Protocols\r\nsec-websocket-accept: \(proof)"))
        #expect(!accepted("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade"))
        #expect(!accepted("HTTP/1.1 101 Switching Protocols\r\nx-note: sec-websocket-accept: \(proof)"))
        #expect(!accepted("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: \(proof)x"))
        #expect(!accepted("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: \(proof)\r\nsec-websocket-accept: x"))
        #expect(!accepted(""))
    }
}

// MARK: - A scripted server

/// JSON a script can hold. Written out as text, so a number no Swift type
/// holds reaches the client as a server would send it.
private enum J: Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    case text(String), number(Int64), bool(Bool), null, list([J]), object([String: J])
    /// A value given as its JSON text.
    case raw(String)
    /// Takes its field out of the object it is put in.
    case absent

    init(stringLiteral value: String) { self = .text(value) }
    init(integerLiteral value: Int64) { self = .number(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(nilLiteral: ()) { self = .null }
    init(arrayLiteral elements: J...) { self = .list(elements) }
    init(dictionaryLiteral elements: (String, J)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
    }

    var json: String {
        switch self {
        case .text(let text):
            let data = try? JSONSerialization.data(
                withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return String(decoding: data ?? Data(), as: UTF8.self)
        case .number(let number): return String(number)
        case .bool(let bool): return bool ? "true" : "false"
        case .null, .absent: return "null"
        case .raw(let text): return text
        case .list(let items): return "[" + items.map(\.json).joined(separator: ",") + "]"
        case .object(let fields):
            let written = fields.sorted { $0.key < $1.key }.compactMap { key, value -> String? in
                if case .absent = value { return nil }
                return J.text(key).json + ":" + value.json
            }
            return "{" + written.joined(separator: ",") + "}"
        }
    }

    /// This object with some fields replaced.
    func with(_ changes: [String: J]) -> J {
        guard case .object(let fields) = self else { return self }
        return .object(fields.merging(changes, uniquingKeysWith: { $1 }))
    }
}

/// A Codex home and the folder its server's socket goes in, laid out as
/// Codex lays them out, under a short folder of the test's own: a socket's
/// path may hold 103 bytes, and its name alone is 64.
private struct Layout: Sendable {
    /// Stands in for /tmp.
    let base: String
    let home: String
    /// As Codex did it before 0.156, with the socket in the home itself.
    let older: Bool
    var control: String { home + "/app-server-control" }
    var link: String { control + "/app-server-control.sock" }
    var folder: String { base + "/codex-daemon-\(getuid())" }
    var socket: String {
        older ? link : folder + "/" + SHA256.hash(data: Data(link.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init(base: String? = nil, home: String = "home", older: Bool = false) throws {
        self.older = older
        if let base {
            self.base = base
        } else {
            var name = Array("/private/tmp/sXXXXX".utf8CString)
            guard mkdtemp(&name) != nil else { throw FakeCodex.Failure() }
            self.base = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        self.home = self.base + "/" + home
        let files = FileManager.default
        let mine: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(atPath: control, withIntermediateDirectories: true, attributes: mine)
        guard !older else { return }
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: mine)
        try files.createSymbolicLink(atPath: link, withDestinationPath: socket)
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }

    /// Points the home's link somewhere else.
    func relink(to end: String) throws {
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: end)
    }

    /// A socket at `path` that listens.
    static func bind(_ path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw FakeCodex.Failure() }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard fd >= 0, bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw FakeCodex.Failure()
        }
        return fd
    }

    func request(callID: String? = "call_1", command: String = "echo hi", directory: String = Said.folder)
        -> CodexServer.Request {
        CodexServer.Request(
            codexHome: URL(fileURLWithPath: home), threadID: Said.thread, callID: callID,
            command: command, directory: directory)
    }
}

/// What the real server says, in the words of 0.179.
private enum Said {
    static let thread = "01a2b3c4-d5e6-7f80-9a1b-2c3d4e5f6071"
    static let turn = "01a2b3c4-d5e6-7f80-9a1b-000000000001"
    static let folder = "/work/project"

    static func session(_ status: J, _ more: [String: J] = [:]) -> J {
        let session: J = ["id": .text(thread), "parentThreadId": nil, "ephemeral": false, "source": "vscode",
                          "status": status, "turns": []]
        return ["result": ["thread": session.with(more), "readState": nil]]
    }
    static let waiting = session(["type": "active", "activeFlags": ["waitingOnApproval"]])
    static let idle = session(["type": "idle"])

    static func asks(
        _ changes: [String: J] = [:], id: J = 7, method: J = "item/commandExecution/requestApproval"
    ) -> J {
        let params: J = [
            "kind": "command", "threadId": .text(thread), "turnId": .text(turn), "itemId": "call_1",
            "startedAtMs": 1, "environmentId": "local", "reason": "Do you want to let this run?",
            "command": "/bin/zsh -lc 'echo hi'", "cwd": .text(folder),
            "commandActions": [["type": "unknown", "command": "echo hi"]],
            "proposedExecpolicyAmendment": ["echo", "hi"],
            "availableDecisions": [
                "accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["echo", "hi"]]], "cancel"],
        ]
        return ["method": method, "id": id, "params": params.with(changes)]
    }

    static func resolved(_ id: J = 7) -> J {
        ["method": "serverRequest/resolved", "params": ["threadId": .text(thread), "requestId": id]]
    }
    static func ended(_ status: J, exit: J = 0, item: J = "call_1", thread: String = Said.thread) -> J {
        ["method": "item/completed", "params": ["threadId": .text(thread), "item": [
            "type": "commandExecution", "id": item, "status": status, "exitCode": exit]]]
    }
    static func turnEnded(_ status: J, thread: String = Said.thread) -> J {
        ["method": "turn/completed", "params": [
            "threadId": .text(thread), "turn": ["id": .text(turn), "status": status]]]
    }
}

/// A stand-in for Codex's background server, on a real socket, following a
/// script with the one client that connects and keeping what it sent.
private final class FakeCodex: Sendable {
    struct Failure: Error {}
    /// The client is gone, or the script has said all it will.
    struct Gone: Error {}

    struct Visit: Sendable {
        var connected = false
        /// Every message the client sent, as text.
        var messages: [String] = []
        var pongs = 0
        var goodbyes = 0
        /// How many bytes the script sent.
        var sent = 0
        /// The client closed its end, so it holds no descriptor for it.
        var left = false

        /// The messages that are no call or notice of the client's own:
        /// its answers to requests, whichever request they name.
        var answers: [String] { messages.filter { !$0.contains("\"method\"") } }
    }

    let layout: Layout
    private let listener: Int32
    private let visit = Mutex(Visit())
    private let stopping = Mutex(false)
    private let finished = DispatchSemaphore(value: 0)

    init(layout: Layout? = nil, _ script: @escaping @Sendable (Visitor) throws -> Void = { try $0.serve() }) throws {
        self.layout = try layout ?? Layout()
        listener = try Layout.bind(self.layout.socket)
        Thread { [self] in
            defer { finished.signal() }
            guard let fd = accept() else { return }
            let visitor = Visitor(fd: fd, codex: self)
            do {
                try script(visitor)
                try visitor.listenToTheEnd()
            } catch {}
            visitor.hangUp()
        }.start()
    }

    private func accept() -> Int32? {
        while true {
            // Asked before looking at `stopping`: a client that came and
            // went is still in the queue.
            let last = stopping.withLock { $0 }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            if poll(&waiting, 1, last ? 0 : 5) > 0 {
                note { $0.connected = true }
                let fd = Darwin.accept(listener, nil, nil)
                guard fd >= 0 else { return nil }
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                return fd
            }
            if last { return nil }
        }
    }

    fileprivate func note(_ change: (inout Visit) -> Void) { visit.withLock { change(&$0) } }

    func answer(
        _ request: CodexServer.Request? = nil, allow: Bool = true, limits: CodexServer.Limits = .patient,
        peerOwner: (Int32) -> uid_t? = CodexServer.peerOwner(of:)
    ) -> CodexServer.Outcome {
        CodexServer.answer(
            request ?? layout.request(), allow: allow, limits: limits, base: layout.base, peerOwner: peerOwner)
    }

    /// Ends the server and says what its client did.
    func finish() -> Visit {
        stopping.withLock { $0 = true }
        if finished.wait(timeout: .now() + 30) == .timedOut { Issue.record("the client never left") }
        close(listener)
        layout.remove()
        return visit.withLock { $0 }
    }

    func waiting(among sessions: [UUID], limits: CodexServer.Limits = .patient) -> Set<UUID> {
        CodexServer.waiting(
            among: sessions, codexHome: URL(fileURLWithPath: layout.home), limits: limits, base: layout.base)
    }

    /// One message from the client.
    struct Sent {
        let method: String?
        let id: J
    }

    /// How one conversation goes. Left alone, it is the real server's.
    struct Play: Sendable {
        var home: String?
        /// What each thread/read is told, the last one from then on.
        var reads = [Said.waiting]
        var resume: J = ["result": ["thread": ["id": .text(Said.thread)], "model": "m"]]
        /// The requests that wait, sent once the session is resumed.
        var asks = [Said.asks()]
        /// Sent in the same breath as the reply to the read that follows.
        var late: [J] = []
        var beforeHello: @Sendable (Visitor) throws -> Void = { _ in }
        var answered: @Sendable (Visitor) throws -> Void = {
            try $0.send(Said.resolved(), Said.ended("completed"))
        }
    }

    /// The server's end of the connection.
    final class Visitor {
        private let fd: Int32
        private let codex: FakeCodex
        private var buffer: [UInt8] = []
        private var open = true
        private var upgraded = false
        /// Bytes left to say. Spent, the server falls silent and only
        /// listens, or hangs up.
        var budget = Int.max
        var hangsUpWhenSpent = false

        init(fd: Int32, codex: FakeCodex) {
            self.fd = fd
            self.codex = codex
        }

        func hangUp() {
            if open { close(fd) }
            open = false
        }

        func listenToTheEnd() throws {
            while true { _ = upgraded ? try read() : Sent(method: "\(try take(1))", id: .null) }
        }

        func write(_ bytes: [UInt8]) throws {
            let allowed = min(budget, bytes.count)
            budget -= allowed
            var sent = 0
            while sent < allowed {
                guard open else { throw Gone() }
                let count = bytes[sent..<allowed].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                guard count > 0 else {
                    codex.note { $0.left = true }
                    throw Gone()
                }
                sent += count
            }
            codex.note { $0.sent += allowed }
            guard allowed < bytes.count else { return }
            if hangsUpWhenSpent { hangUp() } else { try listenToTheEnd() }
            throw Gone()
        }

        /// Messages, all in one write.
        func send(_ messages: J...) throws { try send(messages) }
        func send(_ messages: [J]) throws {
            try write(messages.flatMap { serverFrame(1, Array($0.json.utf8)) })
        }

        private func take(_ count: Int) throws -> [UInt8] {
            while buffer.count < count {
                guard open else { throw Gone() }
                var chunk = [UInt8](repeating: 0, count: 65536)
                let got = Darwin.read(fd, &chunk, chunk.count)
                guard got > 0 else {
                    codex.note { $0.left = true }
                    throw Gone()
                }
                buffer += chunk[..<got]
            }
            defer { buffer.removeFirst(count) }
            return Array(buffer[..<count])
        }

        /// The client's next message. Pongs are counted on the way.
        func read() throws -> Sent {
            while true {
                let head = try take(2)
                var size = Int(head[1] & 127)
                if size == 126 { size = try take(2).reduce(0) { $0 << 8 | Int($1) } }
                if size == 127 { size = try take(8).reduce(0) { $0 << 8 | Int($1) } }
                let mask = try take(4)
                let body = try take(size).enumerated().map { $1 ^ mask[$0 % 4] }
                switch head[0] {
                case 0x81:
                    codex.note { $0.messages.append(String(decoding: body, as: UTF8.self)) }
                    let message = try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any]
                    return Sent(
                        method: message?["method"] as? String,
                        id: (message?["id"] as? Int64).map { .number($0) } ?? .null)
                case 0x8A: codex.note { $0.pongs += 1 }
                case 0x88: codex.note { $0.goodbyes += 1 }
                default: codex.note { $0.messages.append("frame \(head[0])") }
                }
            }
        }

        func upgrade() throws {
            var head: [UInt8] = []
            while !head.suffix(4).elementsEqual("\r\n\r\n".utf8) { head += try take(1) }
            let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
            let name = "Sec-WebSocket-Key: "
            guard let line = lines.first(where: { $0.hasPrefix(name) }) else { throw Gone() }
            let key = line.dropFirst(name.count) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            let proof = Data(Insecure.SHA1.hash(data: Data(key.utf8))).base64EncodedString()
            try write(Array(("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n"
                + "sec-websocket-accept: \(proof)\r\n"
                + "x-codex-websocket-max-unfragmented-message-bytes: 16777216\r\n\r\n").utf8))
            upgraded = true
        }

        /// The part of the real server that one answer uses.
        func serve(_ play: Play = Play()) throws {
            try upgrade()
            var reads = play.reads[...]
            var resumed = false
            while true {
                let sent = try read()
                switch sent.method {
                case "initialize":
                    try play.beforeHello(self)
                    try send(["id": sent.id, "result": [
                        "userAgent": "codex-tui/0.0.0", "codexHome": .text(play.home ?? codex.layout.home),
                        "platformFamily": "unix", "platformOs": "macos"]])
                case "thread/read":
                    let reply = reads.count > 1 ? reads.removeFirst() : reads.first ?? Said.waiting
                    try send([reply.with(["id": sent.id])] + (resumed ? play.late : []))
                case "thread/resume":
                    resumed = true
                    try send([play.resume.with(["id": sent.id])] + play.asks)
                case nil:
                    try play.answered(self)
                default:
                    break
                }
            }
        }
    }
}

extension CodexServer.Limits {
    /// Long enough that a busy machine changes no outcome: every wait here
    /// ends as soon as the server says what is waited for.
    fileprivate static let patient = CodexServer.Limits(
        seconds: 25, appear: 20, settle: 0.05, confirm: 20, running: 20)
    /// For a server that never says it.
    fileprivate static let brief = CodexServer.Limits(
        seconds: 25, appear: 0.1, settle: 0.05, confirm: 0.1, running: 0.1)
    /// For a server that has stopped talking altogether.
    fileprivate static let short = CodexServer.Limits(
        seconds: 0.3, appear: 0.1, settle: 0.05, confirm: 0.1, running: 0.1, bytes: 1 << 30)
    /// For a command that goes on after its approval is confirmed.
    fileprivate static let running = CodexServer.Limits(
        seconds: 25, appear: 20, settle: 0.05, confirm: 20, running: 0.1)
}

// MARK: - Which request a click may answer

/// Judged from the server's messages alone, without a connection.
struct CodexRequestTests {
    typealias Reason = CodexServer.Reason

    private func pick(
        _ messages: J..., callID: String? = "call_1", command: String = "echo hi", folder: String = Said.folder
    ) throws -> Int64 {
        let request = CodexServer.Request(
            codexHome: URL(fileURLWithPath: "/home/a/.codex"), threadID: Said.thread, callID: callID,
            command: command, directory: folder)
        var heard = CodexServer.Heard(thread: Said.thread, request: request)
        for message in messages {
            let parsed = try JSONSerialization.jsonObject(with: Data(message.json.utf8))
            heard.note(try #require(parsed as? [String: Any]))
        }
        return try heard.pick(for: "accept").1
    }

    private static let unmatched = CodexServer.Stop.refused(Reason.other(Reason.unmatched))

    /// By now the server has said that the session waits. So when nothing
    /// fits, something waits all the same, and only the request itself, come
    /// and then settled, says that it is over.
    @Test(arguments: ["call_1", nil])
    func onlyARequestThatWasSettledIsGone(callID: String?) {
        let other = Said.asks(["itemId": "call_2", "command": "/bin/zsh -lc 'echo two'"], id: 8)
        #expect(throws: Self.unmatched) { try pick(callID: callID) }
        #expect(throws: Self.unmatched) { try pick(Said.resolved(), callID: callID) }
        #expect(throws: Self.unmatched) { try pick(other, callID: callID) }
        #expect(throws: Self.unmatched) { try pick(other, Said.resolved(8), callID: callID) }
        let gone = CodexServer.Stop.refused(Reason.gone)
        #expect(throws: gone) { try pick(Said.asks(), Said.resolved(), callID: callID) }
        #expect(throws: gone) { try pick(Said.asks(), other, Said.resolved(), callID: callID) }
    }

    /// Commands are compared byte for byte. Swift calls several of these
    /// pairs equal.
    @Test(arguments: [
        ("echo hi ", "echo hi"), ("echo hi", "echo  hi"), ("echo hi", "echo HI"), ("", "echo hi"),
        ("echo caf\u{e9}", "echo cafe\u{301}"), ("rm a\u{37e} touch b", "rm a; touch b"),
        ("echo \u{212a}", "echo K"), ("echo \u{1fef}id\u{1fef}", "echo `id`"),
        ("echo one\r\necho two", "echo one\necho two"), ("echo a\u{200b}b", "echo ab"),
    ])
    func aDifferentCommandIsNotPicked(shown: String, asked: String) {
        for (shown, asked) in [(shown, asked), (asked, shown)] {
            let message = Said.asks(["command": .text("/bin/zsh -lc '\(asked)'")])
            #expect(throws: CodexServer.Stop.refused(Reason.different)) { try pick(message, command: shown) }
            #expect(throws: Self.unmatched) { try pick(message, callID: nil, command: shown) }
            #expect(throws: Never.self) { try pick(message, command: asked) }
            #expect(throws: Never.self) { try pick(message, callID: nil, command: asked) }
        }
    }

    /// The last ones are no path on either side. Two missing folders do not
    /// agree about where a command runs.
    @Test(arguments: [
        ("/work", "/work/project"), ("/work/project/sub", "/work/project"), ("/work/./project", "/work/project"),
        ("/work/other/../project", "/work/project"), ("/Work/project", "/work/project"), ("/", "/work"),
        ("/work/caf\u{e9}", "/work/cafe\u{301}"), ("work/project", "/work/project"), ("", "/work/project"),
        ("project", "project"), ("", ""), ("", "/"),
    ])
    func aDifferentFolderIsNotPicked(shown: String, asked: String) {
        for (shown, asked) in [(shown, asked), (asked, shown)] {
            let message = Said.asks(["cwd": .text(asked)])
            #expect(throws: CodexServer.Stop.refused(Reason.different)) { try pick(message, folder: shown) }
            #expect(throws: Self.unmatched) { try pick(message, callID: nil, folder: shown) }
        }
    }

    /// Codex keeps the slash a workdir ends in. It is the same folder with
    /// or without one, wherever a link of that name leads.
    @Test(arguments: [("/work/project", "/work/project/"), ("/work/project//", "/work/project"), ("/", "/")])
    func aSlashAtTheEndIsNoOtherFolder(shown: String, asked: String) throws {
        let message = Said.asks(["cwd": .text(asked)])
        #expect(try pick(message, folder: shown) == 7)
        #expect(try pick(message, callID: nil, folder: shown) == 7)
    }

    /// Every field either says one plain command or ends it, whatever odd
    /// value it holds. The ones that may be odd say nothing of what runs.
    @Test(arguments: ["call_1", nil])
    func anOddValueInAnyFieldEndsIt(callID: String?) {
        let odd: [J] = [nil, .absent, 0, 1, true, false, [], [:], [nil], "", "x", ["command"], ["kind": "command"]]
        let empty = 2   // the first two say that there is nothing
        let fields: [(String, allowed: Int)] = [
            ("kind", 0), ("threadId", 0), ("turnId", 0), ("itemId", 0), ("command", 0), ("cwd", 0),
            ("environmentId", 0), ("availableDecisions", 0),
            ("approvalId", empty), ("networkApprovalContext", empty), ("additionalPermissions", empty),
            ("proposedNetworkPolicyAmendments", empty),
            ("startedAtMs", odd.count), ("reason", odd.count), ("commandActions", odd.count),
            ("proposedExecpolicyAmendment", odd.count),
        ]
        for (field, allowed) in fields {
            for (index, value) in odd.enumerated() {
                // A name is a name: these two may be any text at all.
                if case .text = value, field == "turnId" || (field == "itemId" && callID == nil) { continue }
                let picked = try? pick(Said.asks([field: value]), callID: callID)
                #expect(picked == (index < allowed ? 7 : nil), "\(field): \(value.json)")
            }
        }
        #expect((try? pick(Said.asks(["brandNew": nil]), callID: callID)) == nil)
    }

    @Test(arguments: ["\"7\"", "true", "7.5", "7.0", "9223372036854775808", "1e30", "[7]", "{}"])
    func aNumberThatIsNoneIsNotPicked(id: String) {
        #expect(throws: CodexServer.Stop.refused(Reason.unclear)) { try pick(Said.asks(id: .raw(id))) }
    }
}

// MARK: - One answer, against every kind of server

/// The whole exchange over a real socket. In every case an answer reaches
/// the server exactly when the outcome says one may have, and the client
/// has closed its end.
struct CodexServerTests {
    typealias Outcome = CodexServer.Outcome
    typealias Reason = CodexServer.Reason

    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var allow = true
        var limits = CodexServer.Limits.patient
        let outcome: Outcome
        fileprivate let script: @Sendable (FakeCodex.Visitor) throws -> Void

        fileprivate init(
            _ name: String, allow: Bool = true, limits: CodexServer.Limits = .patient, _ outcome: Outcome,
            script: @escaping @Sendable (FakeCodex.Visitor) throws -> Void
        ) {
            testDescription = name
            self.allow = allow
            self.limits = limits
            self.outcome = outcome
            self.script = script
        }

        fileprivate init(
            _ name: String, allow: Bool = true, limits: CodexServer.Limits = .patient, _ outcome: Outcome,
            _ change: @Sendable (inout FakeCodex.Play) -> Void
        ) {
            var play = FakeCodex.Play()
            change(&play)
            self.init(name, allow: allow, limits: limits, outcome) { [play] in try $0.serve(play) }
        }
    }

    /// A server that does not speak as it should.
    static let connections: [Case] = [
        Case("closes at once", .refused(Reason.closed), script: { $0.hangUp() }),
        Case("never answers the handshake", limits: .short, .refused(Reason.slow), script: { _ in }),
        Case("answers with a web page", .refused(Reason.unclear), script: {
            try $0.write(Array("HTTP/1.1 200 OK\r\n\r\nhi".utf8))
        }),
        Case("sends a header without end", .refused(Reason.unclear), script: {
            try $0.write(Array("HTTP/1.1 101 ".utf8) + [UInt8](repeating: 0x61, count: 40_000))
        }),
        Case("says nothing after the handshake", limits: .short, .refused(Reason.slow), script: { try $0.upgrade() }),
        Case("announces a message of a terabyte", .refused(Reason.unclear), script: {
            try $0.upgrade()
            _ = try $0.read()
            try $0.write([0x81, 0x7F, 0, 0, 1, 0, 0, 0, 0, 0])
        }),
        Case("floods", .refused(Reason.unclear), script: {
            try $0.upgrade()
            let line: J = ["method": "x", "params": ["pad": .text(String(repeating: "z", count: 60_000))]]
            while true { try $0.send(line) }
        }),
        Case("floods with small notices", limits: .short, .refused(Reason.slow), script: {
            try $0.upgrade()
            let line: J = ["method": "x"]
            while true { try $0.send([J](repeating: line, count: 100)) }
        }),
        Case("sends pings and never reads the pongs", limits: .short, .refused(Reason.slow), script: {
            try $0.upgrade()
            let ping = serverFrame(9, [UInt8](repeating: 0x61, count: 125))
            while true { try $0.write(ping) }
        }),
        Case("sends a masked frame", .refused(Reason.unclear), script: {
            try $0.upgrade()
            _ = try $0.read()
            try $0.write(serverFrame(1, Array("{}".utf8), masked: true))
        }),
        Case("sends text that is not JSON", .refused(Reason.unclear), script: {
            try $0.upgrade()
            _ = try $0.read()
            try $0.write(serverFrame(1, Array("nope".utf8)))
        }),
        Case("sends JSON nested without end", .refused(Reason.unclear), script: {
            try $0.upgrade()
            _ = try $0.read()
            try $0.write(serverFrame(1, [UInt8](repeating: 0x5B, count: 2 << 20)))
        }),
        Case("says goodbye instead of hello", .refused(Reason.closed), script: {
            try $0.upgrade()
            _ = try $0.read()
            try $0.write(serverFrame(8, [0x03, 0xE8]))
        }),
        Case("does not take the greeting", .refused(Reason.unclear), script: {
            try $0.upgrade()
            try $0.send(["id": $0.read().id, "error": ["code": -32600, "message": "no"]])
        }),
        Case("belongs to another home", .refused(Reason.misplaced)) { $0.home = "/private/tmp" },
        Case("names no home", .refused(Reason.misplaced), script: {
            try $0.upgrade()
            try $0.send(["id": $0.read().id, "result": [:]])
        }),
    ]

    /// What the server says about the session.
    static let sessions: [Case] = [
        Case("the session is another process's", .notServed(Reason.notLoaded)) {
            $0.reads = [Said.session(["type": "notLoaded"])]
        },
        Case("the server never heard of the session", .notServed(Reason.notLoaded)) {
            $0.reads = [["error": ["code": -32600, "message": .text("thread not loaded: \(Said.thread)")]]]
        },
        Case("the server cannot say", .refused(Reason.unclear)) {
            $0.reads = [["error": ["code": -32603, "message": "failed to read thread: disk I/O error"]]]
        },
        Case("another session is not loaded", .refused(Reason.unclear)) {
            $0.reads = [["error": ["code": -32600, "message": "thread not loaded: 01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"]]]
        },
        Case("it tells of another session", .refused(Reason.unclear)) {
            $0.reads = [Said.waiting.with(["result": ["thread": [
                "id": "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff",
                "status": ["type": "active", "activeFlags": ["waitingOnApproval"]]]]])]
        },
        Case("it names no status", .refused(Reason.unclear)) { $0.reads = [Said.session(nil)] },
        Case("a status nobody knows", .refused(Reason.unclear)) { $0.reads = [Said.session(["type": "paused"])] },
        Case("the turn is over", .refused(Reason.notWaiting)) { $0.reads = [Said.idle] },
        Case("the session broke", .refused(Reason.notWaiting)) { $0.reads = [Said.session(["type": "systemError"])] },
        Case("the turn goes on and asks nothing", .refused(Reason.notWaiting)) {
            $0.reads = [Said.session(["type": "active", "activeFlags": []])]
        },
        Case("a session waiting on a question, not an approval", .refused(Reason.notWaiting)) {
            $0.reads = [Said.session(["type": "active", "activeFlags": ["waitingOnUserInput"]])]
        },
        // Codex may still wait, so none of these may be called over.
        Case("the turn goes on and what it waits on is not said", .refused(Reason.unclear)) {
            $0.reads = [Said.session(["type": "active"])]
        },
        Case("what it waits on is no list", .refused(Reason.unclear)) {
            $0.reads = [Said.session(["type": "active", "activeFlags": "waitingOnApproval"])]
        },
        Case("it waits on something nobody knows", .refused(Reason.unclear)) {
            $0.reads = [Said.session(["type": "active", "activeFlags": ["waitingOnUserInput", "waitingOnReview"]])]
        },
        Case("it waits on something nobody knows after joining", .refused(Reason.unclear)) {
            $0.reads = [Said.waiting, Said.session(["type": "active", "activeFlags": ["waitingOnReview"]])]
        },
        Case("a subagent's session", .refused(Reason.subagent)) {
            $0.reads = [Said.session(
                ["type": "active", "activeFlags": ["waitingOnApproval"]],
                ["parentThreadId": "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"])]
        },
        Case("the server is restarting", .refused(Reason.restarting)) {
            $0.resume = ["error": [
                "code": -32600, "data": ["reason": "serverShuttingDown"],
                "message": "Server is draining; retry after reconnecting"]]
        },
        Case("the session cannot be joined", .refused(Reason.unclear)) {
            $0.resume = ["error": ["code": -32600, "message": "already has an active writer"]]
        },
        Case("the prompt was answered while joining", .refused(Reason.notWaiting)) {
            $0.reads = [Said.waiting, Said.idle]
        },
        Case("the session was unloaded while joining", .refused(Reason.notWaiting)) {
            $0.reads = [Said.waiting, Said.session(["type": "notLoaded"])]
        },
    ]

    /// Requests that are not one yes or no to the one command shown.
    static let requests: [Case] = [
        Case("a field nobody has seen before", .refused(Reason.other(Reason.unknown))) {
            $0.asks = [Said.asks(["alsoDeletes": ["/"]])]
        },
        Case("network access", .refused(Reason.other(Reason.network))) {
            $0.asks = [Said.asks([
                "networkApprovalContext": ["host": "x", "protocol": "https"], "command": .absent, "cwd": .absent])]
        },
        Case("network access beside the command", .refused(Reason.other(Reason.network))) {
            $0.asks = [Said.asks(["proposedNetworkPolicyAmendments": []])]
        },
        Case("extra permissions", .refused(Reason.other(Reason.permissions))) {
            $0.asks = [Said.asks(["additionalPermissions": ["network": ["enabled": true]]])]
        },
        Case("another environment", .refused(Reason.other(Reason.environment))) {
            $0.asks = [Said.asks(["environmentId": "cloud-1"])]
        },
        Case("no environment named", .refused(Reason.other(Reason.environment))) {
            $0.asks = [Said.asks(["environmentId": nil])]
        },
        Case("a retry of the same command", .refused(Reason.other(Reason.anything))) {
            $0.asks = [Said.asks(["approvalId": "again"])]
        },
        Case("a human-only checkpoint", .refused(Reason.other(Reason.anything))) {
            $0.asks = [Said.asks(["kind": "humanCommand"])]
        },
        Case("a kind it does not say", .refused(Reason.other(Reason.anything))) {
            $0.asks = [Said.asks(["kind": .absent])]
        },
        Case("input to the terminal this command opened", .refused(Reason.other(Reason.input))) {
            $0.asks = [Said.asks([
                "kind": "writeStdin", "approvalId": "call_2",
                "command": "write_stdin --session-id 51425 'confirm\n'"])]
        },
        Case("an edit under the same id", .refused(Reason.other(Reason.anything))) {
            $0.asks = [Said.asks(method: "item/fileChange/requestApproval")]
        },
        Case("a shell this program does not know", .refused(Reason.other(Reason.unreadable))) {
            $0.asks = [Said.asks(["command": "/usr/bin/python3 -c 'echo hi'"])]
        },
        Case("a program called bash in the project", .refused(Reason.other(Reason.unreadable))) {
            $0.asks = [Said.asks(["command": "/work/project/bash -lc 'echo hi'"])]
        },
        Case("an extra word after the command", .refused(Reason.other(Reason.unreadable))) {
            $0.asks = [Said.asks(["command": "/bin/zsh -lc 'echo hi' rm"])]
        },
        Case("a command that is no text", .refused(Reason.other(Reason.unreadable))) {
            $0.asks = [Said.asks(["command": ["/bin/zsh", "-lc", "echo hi"]])]
        },
        Case("another command", .refused(Reason.different)) {
            $0.asks = [Said.asks(["command": "/bin/zsh -lc 'echo hi; echo ho'"])]
        },
        Case("another folder", .refused(Reason.different)) { $0.asks = [Said.asks(["cwd": "/work"])] },
        Case("a number that is none", .refused(Reason.unclear)) { $0.asks = [Said.asks(id: "7")] },
        Case("the same item id twice", .refused(Reason.several)) {
            $0.asks = [Said.asks(), Said.asks(id: 8)]
        },
        Case("accept is not on offer", .refused(Reason.notOffered)) {
            $0.asks = [Said.asks(["availableDecisions": ["cancel"]])]
        },
        Case("cancel is not on offer", allow: false, .refused(Reason.notOffered)) {
            $0.asks = [Said.asks(["availableDecisions": ["accept", "decline"]])]
        },
        Case("nothing is said to be on offer", .refused(Reason.notOffered)) {
            $0.asks = [Said.asks(["availableDecisions": .absent])]
        },
        Case("accept only in another shape", .refused(Reason.notOffered)) {
            $0.asks = [Said.asks(["availableDecisions": [["accept": true], "acceptForSession", "cancel"]])]
        },
        // The real server keeps a human-only checkpoint from a client that did
        // not ask for those, and says nothing about keeping it.
        Case("the request never comes", limits: .brief, .refused(Reason.other(Reason.unmatched))) { $0.asks = [] },
        Case("only another session's request comes", limits: .brief, .refused(Reason.other(Reason.unmatched))) {
            $0.asks = [Said.asks(["threadId": "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"])]
        },
        Case("only another request comes", limits: .brief, .refused(Reason.other(Reason.unmatched))) {
            $0.asks = [Said.asks(["itemId": "call_2"])]
        },
        Case("the request was settled before we could answer", .refused(Reason.gone)) {
            $0.asks = [Said.asks(), Said.resolved()]
        },
        Case("one number for two requests", .refused(Reason.unclear)) {
            $0.asks = [Said.asks(["itemId": "call_2", "command": "/bin/zsh -lc 'rm -rf x'"]), Said.asks()]
        },
    ]

    /// What becomes of an answer that was sent.
    static let answers: [Case] = [
        Case("a normal answer", .answered, script: { try $0.serve() }),
        Case("the command fails", .answered) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("failed", exit: 1)) }
        },
        // Approved, and stopped by the person's ESC at the same moment. The
        // real server says the same whether the command had started or not.
        // Another client's reply that Codex cannot read ends this way too.
        Case("the command is stopped", .unconfirmed(Reason.stopped)) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("failed", exit: nil)) }
        },
        Case("we say no, and the command is stopped", allow: false, .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("failed", exit: nil)) }
        },
        Case("the command is still running", limits: .running, .answered) {
            $0.answered = { try $0.send(Said.resolved()) }
        },
        Case("never confirms the answer", limits: .brief, .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { _ in }
        },
        Case("confirms another request", limits: .brief, .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved(8), Said.resolved("7"), Said.resolved(.raw("7.0")), Said.ended("completed")) }
        },
        Case("breaks off right after our answer", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { $0.hangUp() }
        },
        Case("confirms, then breaks off", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved()); $0.hangUp() }
        },
        Case("answers our answer with nonsense", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.write(serverFrame(1, Array("nope".utf8))) }
        },
        Case("somebody else said no first", .unconfirmed(Reason.overtaken)) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("declined", exit: nil)) }
        },
        Case("we say no, somebody else had said yes", allow: false, .unconfirmed(Reason.overtaken)) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("completed")) }
        },
        Case("the same, and the command is still running", allow: false, limits: .brief,
             .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved()) }
        },
        Case("we say no and it counts", allow: false, .answered) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("declined", exit: nil)) }
        },
        Case("we say no to an older server", allow: false, .answered) {
            $0.answered = { try $0.send(Said.resolved(), Said.turnEnded("interrupted")) }
        },
        // All an older server says when somebody else had said no. But an ESC
        // right after our yes looks the same on every one, and there the
        // command goes on running.
        Case("we say yes, and only the turn is said to be cut short", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved(), Said.turnEnded("interrupted")) }
        },
        Case("the turn ends without a word about the command", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved(), Said.turnEnded("completed")) }
        },
        Case("an end nobody knows", .unconfirmed(Reason.unconfirmed)) {
            $0.answered = { try $0.send(Said.resolved(), Said.ended("parked")) }
        },
        Case("another session's turn ends", limits: .running, .answered) {
            $0.answered = { try $0.send(
                Said.resolved(), Said.turnEnded("interrupted", thread: "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff")) }
        },
        Case("news of other commands says nothing about ours", .answered) {
            $0.answered = { try $0.send(
                Said.resolved(), Said.ended("declined", exit: nil, item: "call_2"),
                Said.ended("declined", exit: nil, thread: "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"), Said.ended("completed")) }
        },
    ]

    @Test(arguments: connections + sessions + requests + answers)
    func theOutcomeSaysWhatHappened(_ one: Case) throws {
        let codex = try FakeCodex(one.script)
        let started = ContinuousClock.now
        let outcome = codex.answer(allow: one.allow, limits: one.limits)
        let took = ContinuousClock.now - started
        let visit = codex.finish()
        #expect(outcome == one.outcome)
        switch outcome {
        case .answered, .unconfirmed:
            #expect(visit.answers == ["{\"id\":7,\"result\":{\"decision\":\"\(one.allow ? "accept" : "cancel")\"}}"])
            if case .unconfirmed(let why) = outcome { #expect(why.hasSuffix("Check the session in the terminal.")) }
        case .refused(let why):
            #expect(visit.answers.isEmpty)
            // Codex may be left waiting, so it says where to answer, unless
            // the server's own word is that nothing waits any more.
            #expect(why.hasSuffix("Answer it in the terminal.") || [Reason.gone, Reason.notWaiting].contains(why))
        case .notServed:
            #expect(visit.answers.isEmpty)
        }
        #expect(visit.left || one.testDescription.contains("breaks off") || one.testDescription == "closes at once")
        #expect(took < .seconds(20))
    }

    // MARK: What is said, and what never is

    /// The whole of what a server hears, in order, and nothing beside it.
    /// No override, no turn asked for, no capability that would have it send
    /// human-only checkpoints.
    @Test func itAsksOnlyWhatOneAnswerNeeds() throws {
        let codex = try FakeCodex()
        #expect(codex.answer() == .answered)
        let visit = codex.finish()
        let thread = "\"threadId\":\"\(Said.thread)\""
        #expect(visit.goodbyes == 1)
        try #require(visit.messages.count == 6)
        #expect(Array(visit.messages[1...]) == [
            "{\"method\":\"initialized\"}",
            "{\"id\":2,\"method\":\"thread/read\",\"params\":{\(thread)}}",
            "{\"id\":3,\"method\":\"thread/resume\",\"params\":{\"excludeTurns\":true,\(thread)}}",
            "{\"id\":4,\"method\":\"thread/read\",\"params\":{\(thread)}}",
            "{\"id\":7,\"result\":{\"decision\":\"accept\"}}",
        ])
        let hello = try #require(
            JSONSerialization.jsonObject(with: Data(visit.messages[0].utf8)) as? [String: Any])
        #expect(hello["method"] as? String == "initialize")
        let params = try #require(hello["params"] as? [String: Any])
        #expect(Set(params.keys) == ["clientInfo", "capabilities"])
        #expect(params["clientInfo"] as? [String: String] == CodexServer.clientInfo)
        let capabilities = try #require(params["capabilities"] as? [String: Any])
        #expect(Set(capabilities.keys) == ["experimentalApi", "optOutNotificationMethods"])
        #expect(capabilities["experimentalApi"] as? Bool == true)
        #expect(capabilities["optOutNotificationMethods"] as? [String] == CodexServer.unneeded)
    }

    /// The server adopts the name of whoever connects for every session it
    /// runs, unless it is one of the two it reserves.
    @Test func theServerDoesNotTakeOnOurName() {
        #expect(CodexServer.clientInfo["name"] == "codex_app_server_daemon")
        #expect(CodexServer.clientInfo["title"] == "SwarmBar")
        #expect(CodexServer.clientInfo["version"] != nil)
        // What the outcome rests on must not be among what is turned off.
        for needed in ["serverRequest/resolved", "item/completed", "turn/completed"] {
            #expect(!CodexServer.unneeded.contains(needed))
        }
    }

    /// Any reply counts as an answer on the real server, an error for a
    /// method the client does not know included, and it sends requests to
    /// clients that asked for none. All but the one are left alone.
    @Test func noOtherRequestIsEverRepliedTo() throws {
        let other = "01a2b3c4-d5e6-7f80-9a1b-ffffffffffff"
        let strangers: [J] = [
            Said.asks(["threadId": .text(other), "itemId": "call_9"], id: 1),
            Said.asks(["itemId": "call_2", "command": "/bin/zsh -lc 'rm -rf x'"], id: 2),
            Said.asks(["itemId": "call_3"], id: 3, method: "item/fileChange/requestApproval"),
            Said.asks(["itemId": "call_4"], id: 4, method: "item/permissions/requestApproval"),
            Said.asks(["itemId": "call_5"], id: 5, method: "item/tool/requestUserInput"),
            Said.asks(["itemId": "call_6"], id: 6, method: "mcpServer/elicitation/request"),
            ["method": "no/such/method", "id": 9],
            ["method": "no/such/method", "id": "text", "params": ["threadId": .text(Said.thread)]],
            Said.asks(["itemId": "call_1"], id: 10, method: "execCommandApproval").with(["params": nil]),
        ]
        var play = FakeCodex.Play()
        play.beforeHello = { try $0.send(strangers) }
        play.asks = [Said.asks()]
        play.late = [["method": "no/such/method", "id": 11]]
        play.answered = {
            try $0.send(["method": "no/such/method", "id": 12], Said.resolved())
            try $0.send(["method": "no/such/method", "id": 13], Said.ended("completed"))
        }
        let codex = try FakeCodex { [play] in try $0.serve(play) }
        #expect(codex.answer() == .answered)
        #expect(codex.finish().answers == ["{\"id\":7,\"result\":{\"decision\":\"accept\"}}"])
    }

    /// Pings and a message in three pieces are ordinary traffic.
    @Test func pingsArePaidBack() throws {
        var play = FakeCodex.Play()
        play.beforeHello = {
            let text = Array("{\"method\":\"note\",\"params\":{\"a\":\"\(String(repeating: "b", count: 300))\"}}".utf8)
            try $0.write(serverFrame(9, Array("hello".utf8)))
            try $0.write(serverFrame(1, Array(text[..<10]), last: false) + serverFrame(9, Array("mid".utf8))
                + serverFrame(0, Array(text[10..<200]), last: false) + serverFrame(0, Array(text[200...])))
        }
        let codex = try FakeCodex { [play] in try $0.serve(play) }
        #expect(codex.answer() == .answered)
        #expect(codex.finish().pongs == 2)
    }

    /// Foundation writes a session's id in upper case and Codex in lower.
    @Test func aSessionIsNamedTheWayCodexDoes() throws {
        let codex = try FakeCodex()
        var request = codex.layout.request()
        request.threadID = Said.thread.uppercased()
        #expect(codex.answer(request) == .answered)
        #expect(codex.finish().messages.contains { $0.contains(Said.thread) })
    }

    @Test(arguments: ["", "nope", "01a2b3c4d5e67f809a1b2c3d4e5f6071", "../../etc"])
    func aSessionThatIsNoIDReachesNobody(id: String) throws {
        let codex = try FakeCodex()
        var request = codex.layout.request()
        request.threadID = id
        #expect(codex.answer(request) == .refused(Reason.unchecked))
        #expect(!codex.finish().connected)
    }

    // MARK: Which request

    /// An odd command and folder that are the same bytes are answered.
    @Test(arguments: [
        "echo caf\u{e9} cafe\u{301}", "cat <<'EOF'\nfirst\r\n\ttabbed\n\nEOF", "printf '%s' \"it's\" \\\\ `true` # note",
        "   ", "", "echo \u{1f680} \u{202e}abc",
    ])
    func theSameBytesAreAnswered(command: String) throws {
        let line = "/bin/zsh -lc '" + command.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        let codex = try FakeCodex { visitor in
            var play = FakeCodex.Play()
            play.asks = [Said.asks(["command": .text(line), "cwd": "/work/\u{6f22} \"odd\""])]
            try visitor.serve(play)
        }
        #expect(codex.answer(codex.layout.request(command: command, directory: "/work/\u{6f22} \"odd\"")) == .answered)
        #expect(codex.finish().answers.count == 1)
    }

    private static let two = [
        Said.asks(id: 0), Said.asks(["itemId": "call_2", "command": "/bin/zsh -lc 'echo two'"], id: 1),
    ]

    /// Two prompts wait and the row's is answered, whichever is in front.
    @Test func theRowsOwnRequestIsAnswered() throws {
        var play = FakeCodex.Play()
        play.asks = Self.two
        play.answered = { try $0.send(Said.resolved(1), Said.ended("completed", item: "call_2")) }
        let codex = try FakeCodex { [play] in try $0.serve(play) }
        #expect(codex.answer(codex.layout.request(callID: "call_2", command: "echo two")) == .answered)
        #expect(codex.finish().answers == ["{\"id\":1,\"result\":{\"decision\":\"accept\"}}"])
        // The first one's id with the second one's text is neither.
        let mixed = try FakeCodex { [play] in try $0.serve(play) }
        #expect(mixed.answer(mixed.layout.request(command: "echo two")) == .refused(Reason.different))
        #expect(mixed.finish().answers.isEmpty)
    }

    /// In code mode the server names the item itself, so the row has no id
    /// for it and the command and folder must single one out.
    @Test func codeModeIsMatchedByItsCommand() throws {
        var play = FakeCodex.Play()
        play.asks = [
            Said.asks(["itemId": "exec-1", "command": "/bin/zsh -lc 'echo one'"], id: 0),
            Said.asks(["itemId": "exec-2", "command": "/bin/zsh -lc 'echo two'"], id: 1),
        ]
        play.answered = { try $0.send(Said.resolved(1), Said.ended("completed", item: "exec-2")) }
        let codex = try FakeCodex { [play] in try $0.serve(play) }
        #expect(codex.answer(codex.layout.request(callID: nil, command: "echo two")) == .answered)
        #expect(codex.finish().answers == ["{\"id\":1,\"result\":{\"decision\":\"accept\"}}"])
    }

    /// The server hands waiting requests over one at a time, and its reply
    /// to a later question can overtake the second. So a twin that comes
    /// after that reply still counts.
    @Test func twoAlikeInCodeModeAreNeitherAnswered() throws {
        let twin = Said.asks(["itemId": "exec-2"], id: 8)
        let more = Said.asks(["itemId": "exec-2", "additionalPermissions": ["network": ["enabled": true]]], id: 8)
        for (asks, late) in [([twin], []), ([], [twin]), ([more], []), ([], [Self.two[1], more])] as [([J], [J])] {
            let codex = try FakeCodex { visitor in
                var play = FakeCodex.Play()
                play.asks = [Said.asks(["itemId": "exec-1"])] + asks
                play.late = late
                try visitor.serve(play)
            }
            #expect(codex.answer(codex.layout.request(callID: nil)) == .refused(Reason.several))
            #expect(codex.finish().answers.isEmpty)
        }
        // One of the two settled in the meantime leaves one.
        let codex = try FakeCodex { visitor in
            var play = FakeCodex.Play()
            play.asks = [twin, Said.asks(["itemId": "exec-1"]), Said.resolved(8)]
            play.answered = { try $0.send(Said.resolved(), Said.ended("completed", item: "exec-1")) }
            try visitor.serve(play)
        }
        #expect(codex.answer(codex.layout.request(callID: nil)) == .answered)
        #expect(codex.finish().answers == ["{\"id\":7,\"result\":{\"decision\":\"accept\"}}"])
    }

    /// Without an id the row's own request can look like another: its login
    /// shell is no system one, its folder is spelled another way, its command
    /// is not told. Codex still waits, so the person is sent to the terminal
    /// and not told that it is over.
    @Test func inCodeModeWhatDoesNotFitMayBeTheRowsOwn() throws {
        let changes: [[String: J]] = [
            ["command": "/opt/tools/bin/bash -lc 'echo hi'"], ["cwd": "/work/./project"],
            ["command": "<command included NUL byte>"],
            ["networkApprovalContext": ["host": "x", "protocol": "https"], "command": .absent, "cwd": .absent],
        ]
        for change in changes {
            let codex = try FakeCodex { visitor in
                var play = FakeCodex.Play()
                play.asks = [Said.asks(change.merging(["itemId": "exec-1"], uniquingKeysWith: { $1 }))]
                try visitor.serve(play)
            }
            #expect(codex.answer(codex.layout.request(callID: nil), limits: .brief)
                == .refused(Reason.other(Reason.unmatched)), "\(J.object(change).json)")
            #expect(codex.finish().answers.isEmpty)
        }
    }

    @Test func codeModeStillAsksForNothingMore() throws {
        let codex = try FakeCodex { visitor in
            var play = FakeCodex.Play()
            play.asks = [Said.asks(["itemId": "exec-1", "additionalPermissions": ["network": ["enabled": true]]])]
            try visitor.serve(play)
        }
        #expect(codex.answer(codex.layout.request(callID: nil)) == .refused(Reason.other(Reason.permissions)))
        #expect(codex.finish().answers.isEmpty)
    }

    /// An id is one counter for every session of the server, so it goes back
    /// exactly as it came or not at all.
    @Test(arguments: ["0", "-3", "9007199254740993", "9223372036854775807"])
    func aRequestsNumberGoesBackExactly(id: String) throws {
        let codex = try FakeCodex { visitor in
            var play = FakeCodex.Play()
            play.asks = [Said.asks(id: .raw(id))]
            play.answered = { try $0.send(Said.resolved(.raw(id)), Said.ended("completed")) }
            try visitor.serve(play)
        }
        #expect(codex.answer() == .answered)
        #expect(codex.finish().answers == ["{\"id\":\(id),\"result\":{\"decision\":\"accept\"}}"])
    }

    // MARK: Time and resources

    /// A server that goes quiet, or away, after any byte it sends. What was
    /// sent decides the outcome, and the time limit holds.
    @Test(arguments: [false, true])
    func aServerMayStopAtAnyByte(hangsUp: Bool) throws {
        let whole = try FakeCodex()
        #expect(whole.answer() == .answered)
        let total = whole.finish().sent
        try #require(total > 500)
        let points = Array(stride(from: 0, to: total, by: 23)) + [total - 1]
        let failures = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: points.count) { index in
            guard let codex = try? FakeCodex({ visitor in
                visitor.budget = points[index]
                visitor.hangsUpWhenSpent = hangsUp
                try visitor.serve()
            }) else { return failures.withLock { $0.append("no server at \(points[index])") } }
            let started = ContinuousClock.now
            let outcome = codex.answer(limits: .short)
            let took = ContinuousClock.now - started
            let answers = codex.finish().answers.count
            let honest = switch outcome {
            case .answered, .unconfirmed: answers == 1
            case .refused: answers == 0
            case .notServed: false
            }
            if !honest || took > .seconds(3) {
                failures.withLock { $0.append("byte \(points[index]): \(outcome), \(answers) answers, \(took)") }
            }
        }
        #expect(failures.withLock { $0 } == [])
    }

    /// Bytes that keep coming one by one do not stretch the time either.
    @Test func aTrickleIsCutOff() throws {
        let codex = try FakeCodex { visitor in
            try visitor.upgrade()
            _ = try visitor.read()
            let pad: J = ["method": "x", "params": .text(String(repeating: "z", count: 60_000))]
            for byte in serverFrame(1, Array(pad.json.utf8)) {
                try visitor.write([byte])
                usleep(1000)
            }
        }
        let started = ContinuousClock.now
        #expect(codex.answer(limits: .short) == .refused(Reason.slow))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(codex.finish().left)
    }

    @Test func theAppWaitsSecondsNotMinutes() {
        let limits = CodexServer.Limits()
        #expect(limits.seconds <= 6)
        #expect(limits.appear + limits.settle + limits.confirm * 2 <= limits.seconds)
        #expect(limits.bytes <= 8 << 20)
        #expect(limits.message <= limits.bytes)
    }

    /// The app ignores SIGPIPE today, and this must not depend on it.
    @Test func theSocketRaisesNoSignalAndIsNotInherited() throws {
        let fd = try CodexServer.openSocket()
        defer { close(fd) }
        var on: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, &size) == 0)
        #expect(on != 0)
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
    }

    /// A server that has gone leaves its socket behind, so this is the path
    /// that is taken again and again.
    ///
    /// Tests beside this one open sockets too, so how many are open says
    /// nothing. But theirs are soon connected, named or closed. One that was
    /// refused and forgotten stays as it is.
    @Test func aRefusedConnectionLeavesNoDescriptor() throws {
        let layout = try Layout()
        defer { layout.remove() }
        close(try Layout.bind(layout.socket))
        for _ in 0..<200 { #expect(outcome(layout) == .notServed(Reason.noServer)) }
        var left = Self.idleSockets()
        let patience = ContinuousClock.now + .seconds(30)
        while !left.isEmpty, ContinuousClock.now < patience {
            usleep(1000)
            left.formIntersection(Self.idleSockets())
        }
        #expect(left.isEmpty)
    }

    /// The unix sockets of this process with no name and nobody at the other
    /// end. The kernel numbers every one of them anew, so none is taken for
    /// another that had its descriptor before.
    private static func idleSockets() -> Set<UInt64> {
        Set((0..<Int32(4096)).compactMap { fd in
            var found = stat(), name = sockaddr_un(), peer = sockaddr_un()
            guard fstat(fd, &found) == 0, found.st_mode & S_IFMT == S_IFSOCK,
                  address(of: fd, by: getsockname, &name), name.sun_family == AF_UNIX, name.sun_path.0 == 0,
                  !address(of: fd, by: getpeername, &peer), errno == ENOTCONN
            else { return nil }
            return found.st_ino
        })
    }

    private static func address(
        of fd: Int32, by ask: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32,
        _ address: inout sockaddr_un
    ) -> Bool {
        var size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ask(fd, $0, &size) == 0 }
        }
    }

    // MARK: Finding the server

    private func outcome(_ layout: Layout, base: String? = nil) -> Outcome {
        CodexServer.answer(layout.request(), allow: true, limits: .short, base: base ?? layout.base)
    }

    /// Nothing there means no server holds the session.
    @Test func aHomeWithoutAServerIsNotServed() throws {
        let layout = try Layout()
        defer { layout.remove() }
        let none = Outcome.notServed(Reason.noServer)
        // The link of a server whose socket is gone, then its folder. While
        // it is empty it does not matter whose the folder is, or how open.
        #expect(outcome(layout) == none)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: layout.folder)
        #expect(outcome(layout) == none)
        try FileManager.default.removeItem(atPath: layout.folder)
        #expect(outcome(layout) == none)
        try FileManager.default.removeItem(atPath: layout.link)
        #expect(outcome(layout) == none)
        try FileManager.default.removeItem(atPath: layout.control)
        #expect(outcome(layout) == none)
        // The form the app calls, which looks in the real place.
        #expect(CodexServer.answer(layout.request(), allow: true) == none)
        try FileManager.default.removeItem(atPath: layout.home)
        #expect(outcome(layout) == none)
        #expect(CodexServer.answer(layout.request(), allow: false) == none)
        // A socket in the home itself outlives its server, and the Mac's next
        // start, and Codex clears it away only to start another. A person may
        // have opened the folder up since.
        let older = try Layout(older: true)
        defer { older.remove() }
        close(try Layout.bind(older.socket))
        #expect(outcome(older) == none)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: older.control)
        #expect(outcome(older) == none)
        // The form the app calls.
        #expect(CodexServer.answer(older.request(), allow: true) == none)
    }

    /// A plain `codex` of before 0.156 joins a server that runs, so its
    /// sessions have no terminal to be answered in either, and nor has one of
    /// today's that finds an old server still running. All that is checked of
    /// a later server is checked of it.
    @Test func aServerFromBeforeTheLinkIsAnsweredWhereItIs() throws {
        for (allow, ended) in [(true, Said.ended("completed")), (false, Said.turnEnded("interrupted"))] {
            let codex = try FakeCodex(layout: Layout(older: true)) { visitor in
                var play = FakeCodex.Play()
                play.answered = { try $0.send(Said.resolved(), ended) }
                try visitor.serve(play)
            }
            #expect(codex.answer(allow: allow) == .answered)
            #expect(codex.finish().answers
                == ["{\"id\":7,\"result\":{\"decision\":\"\(allow ? "accept" : "cancel")\"}}"])
        }
        var elsewhere = FakeCodex.Play(), another = FakeCodex.Play()
        elsewhere.reads = [Said.session(["type": "notLoaded"])]
        another.asks = [Said.asks(["cwd": "/"])]
        for (play, expected) in [(elsewhere, Outcome.notServed(Reason.notLoaded)), (another, .refused(Reason.different))] {
            let codex = try FakeCodex(layout: Layout(older: true)) { try $0.serve(play) }
            #expect(codex.answer() == expected)
            #expect(codex.finish().answers.isEmpty)
        }
        // Another home's, by its folder linked to or by its socket moved
        // here, says whose it is.
        for byLink in [true, false] {
            let files = FileManager.default
            let codex = try FakeCodex(layout: Layout(home: "other", older: true))
            let mine = try Layout(base: codex.layout.base, home: "mine", older: true)
            if byLink {
                try files.removeItem(atPath: mine.control)
                try files.createSymbolicLink(atPath: mine.control, withDestinationPath: codex.layout.control)
            } else {
                #expect(rename(codex.layout.socket, mine.socket) == 0)
            }
            #expect(codex.answer(mine.request()) == .refused(Reason.misplaced), "\(byLink)")
            let visit = codex.finish()
            #expect(visit.connected)
            #expect(visit.messages.count == 1)
        }
    }

    /// A server that is killed leaves its link behind. In a home that was
    /// moved since, or copied from another user or Mac, it is not the link
    /// Codex would make, and Codex starts no server over it. The sessions run
    /// in their terminals from then on, and to refuse here would keep every
    /// answer from them for good.
    @Test func aLeftoverLinkToNothingIsNoServer() throws {
        let none = Outcome.notServed(Reason.noServer)
        for folder in ["codex-daemon-\(getuid())", "codex-daemon-\(getuid() + 1)"] {
            let layout = try Layout()
            defer { layout.remove() }
            try layout.relink(to: layout.base + "/" + folder + "/" + Self.name)
            #expect(outcome(layout) == none, "\(folder)")
            // A Mac that was restarted since has no folder either.
            try FileManager.default.removeItem(atPath: layout.folder)
            #expect(outcome(layout) == none, "\(folder)")
        }
        // As a Mac and a Linux host write it, for a user that is nobody here.
        let layout = try Layout()
        defer { layout.remove() }
        for root in ["/private/tmp", "/tmp"] {
            try layout.relink(to: root + "/codex-daemon-4000000000/" + Self.name)
            #expect(outcome(layout) == none, "\(root)")
        }
    }

    /// The name of some other home's socket.
    private static let name = String(repeating: "0a", count: 32)

    /// With anything at its end there may be a server yet, and for a socket
    /// only connecting would tell, to a server that may be another home's. An
    /// end where Codex puts no socket is not even looked at: a path that
    /// somebody else chose can hang.
    @Test func aLinkThatDoesNotFitIsRefusedUnlessItLeadsToNothing() throws {
        let files = FileManager.default, name = Self.name
        let other = "codex-daemon-\(getuid() + 1)"
        let ends: [(String, String, (Layout) throws -> Void)] = [
            ("a socket nobody listens on any more", "codex-daemon-\(getuid())/\(name)", { layout in
                close(try Layout.bind(layout.folder + "/" + name))
            }),
            ("a file", "codex-daemon-\(getuid())/\(name)", { layout in
                #expect(files.createFile(atPath: layout.folder + "/" + name, contents: nil))
            }),
            ("a folder that cannot be looked into", "\(other)/\(name)", { layout in
                try files.createDirectory(
                    atPath: layout.base + "/" + other, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
            }),
            ("a folder that is a link", "\(other)/\(name)", { layout in
                try files.createSymbolicLink(atPath: layout.base + "/" + other, withDestinationPath: layout.folder)
            }),
            ("a folder that is none of Codex's", "elsewhere/\(name)", { _ in }),
            ("a folder of nobody's", "codex-daemon-me/\(name)", { _ in }),
            ("a name Codex does not give", "codex-daemon-\(getuid())/app-server.sock", { _ in }),
            ("a name too long", "codex-daemon-\(getuid())/\(name)0", { _ in }),
            ("a folder further down", "codex-daemon-\(getuid())/\(other)/\(name)", { _ in }),
        ]
        for (what, end, change) in ends {
            let layout = try Layout()
            defer { layout.remove() }
            try layout.relink(to: layout.base + "/" + end)
            try change(layout)
            #expect(outcome(layout) == .refused(Reason.misplaced), "\(what)")
            // So that it can be taken away.
            chmod(layout.base + "/" + other, 0o700)
        }
        let layout = try Layout()
        defer { layout.remove() }
        for end in ["../../codex-daemon-\(getuid())/\(name)", "/nowhere/codex-daemon-\(getuid())/\(name)", "/", "x"] {
            try layout.relink(to: end)
            #expect(outcome(layout) == .refused(Reason.misplaced), "\(end)")
        }
        // Another home's server, with nothing at this home's own place.
        let codex = try FakeCodex(layout: Layout(home: "other"))
        let mine = try Layout(base: codex.layout.base, home: "mine")
        try mine.relink(to: codex.layout.socket)
        #expect(outcome(mine) == .refused(Reason.misplaced))
        #expect(!codex.finish().connected)
    }

    /// Something unexpected in the server's place says nothing about who
    /// holds the session, and nothing connects to it.
    @Test func aServerInTheWrongPlaceIsRefused() throws {
        let files = FileManager.default
        let changes: [(String, (Layout) throws -> Void)] = [
            ("a link to another home's server", { layout in
                let other = try Layout(base: layout.base, home: "other")
                try files.removeItem(atPath: layout.link)
                try files.createSymbolicLink(atPath: layout.link, withDestinationPath: other.socket)
            }),
            ("a file where the link should be", { layout in
                try files.removeItem(atPath: layout.link)
                #expect(files.createFile(atPath: layout.link, contents: nil))
            }),
            ("a pipe where the link should be", { layout in
                try files.removeItem(atPath: layout.link)
                #expect(mkfifo(layout.link, 0o600) == 0)
            }),
            ("a folder where the link should be", { layout in
                try files.removeItem(atPath: layout.link)
                try files.createDirectory(atPath: layout.link, withIntermediateDirectories: false)
            }),
            ("a relative link", { layout in
                try files.removeItem(atPath: layout.link)
                try files.createSymbolicLink(
                    atPath: layout.link, withDestinationPath: "../.." + layout.socket.dropFirst(layout.base.count))
            }),
            ("a folder others can enter", { layout in
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: layout.folder)
            }),
            ("a folder that is a link", { layout in
                try files.moveItem(atPath: layout.folder, toPath: layout.base + "/moved")
                try files.createSymbolicLink(atPath: layout.folder, withDestinationPath: layout.base + "/moved")
            }),
        ]
        for (name, change) in changes {
            let codex = try FakeCodex()
            try change(codex.layout)
            #expect(codex.answer() == .refused(Reason.misplaced), "\(name)")
            #expect(!codex.finish().connected, "\(name)")
        }
        let layout = try Layout()
        defer { layout.remove() }
        #expect(files.createFile(atPath: layout.socket, contents: nil))
        #expect(outcome(layout) == .refused(Reason.misplaced))
    }

    /// A place that cannot be looked at may well hold the server.
    @Test func aPlaceThatCannotBeReadIsNotNothing() throws {
        let codex = try FakeCodex()
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: codex.layout.control)
        #expect(codex.answer() == .refused(Reason.unchecked))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.layout.control)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: codex.layout.home)
        #expect(codex.answer() == .refused(Reason.unchecked))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.layout.home)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: codex.layout.folder)
        #expect(codex.answer() == .refused(Reason.misplaced))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.layout.folder)
        #expect(!codex.finish().connected)
        // Not even whether Codex's folder is there.
        let mine = try Layout(), closed = try Layout()
        defer { mine.remove(); closed.remove() }
        try mine.relink(to: closed.folder + "/" + Self.name)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.base)
        #expect(outcome(mine, base: closed.base) == .refused(Reason.misplaced))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.base)
        // A socket in the home itself, or one by a path longer than any
        // socket's may be, which its server knew by a shorter one.
        let older = try FakeCodex(layout: Layout(older: true))
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: older.layout.control)
        #expect(older.answer() == .refused(Reason.unchecked))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: older.layout.control)
        #expect(!older.finish().connected)
        let long = try Layout(home: String(repeating: "h", count: 80), older: true)
        defer { long.remove() }
        try files.createSymbolicLink(atPath: long.base + "/short", withDestinationPath: long.control)
        close(try Layout.bind(long.base + "/short/app-server-control.sock"))
        #expect(files.fileExists(atPath: long.socket))
        #expect(outcome(long) == .refused(Reason.unchecked))
    }

    /// The process at the other end must be the home's owner's own.
    @Test func aStrangerOnTheSocketIsToldNothing() throws {
        for (stranger, older) in [(getuid() + 1, false), (nil, false), (getuid() + 1, true), (nil, true)] as [(uid_t?, Bool)] {
            let codex = try FakeCodex(layout: Layout(older: older)) { _ = try $0.read() }
            #expect(codex.answer(peerOwner: { _ in stranger }) == .refused(Reason.misplaced))
            let visit = codex.finish()
            #expect(visit.connected)
            #expect(visit.messages.isEmpty)
        }
        let codex = try FakeCodex()
        defer { _ = codex.finish() }
        let fd = try CodexServer.openSocket()
        defer { close(fd) }
        #expect(CodexServer.peerOwner(of: fd) == nil)
    }

    /// Codex names the socket after the home's real path, and says that
    /// path or the one it was started with.
    @Test func aHomeReachedThroughALinkIsTheSameHome() throws {
        for saysReal in [true, false] {
            let layout = try Layout()
            let alias = layout.base + "/alias"
            try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: layout.home)
            let codex = try FakeCodex(layout: layout) { visitor in
                var play = FakeCodex.Play()
                play.home = saysReal ? layout.home : alias
                try visitor.serve(play)
            }
            var request = layout.request()
            request.codexHome = URL(fileURLWithPath: alias)
            #expect(codex.answer(request) == .answered)
            #expect(codex.finish().answers.count == 1)
        }
    }
}

/// Asking a server how its sessions stand, which every pass may do.
struct CodexServerLookTests {
    private static let session = UUID(uuidString: Said.thread)!

    @Test func onlyASessionThatWaitsOnAnApprovalIsNamed() throws {
        let asking = Said.session(["type": "active", "activeFlags": ["waitingOnUserInput"]])
        let subagent = Said.session(
            ["type": "active", "activeFlags": ["waitingOnApproval"]], ["parentThreadId": "01a2b3c4-d5e6-7f80-9a1b-000000000009"])
        for (read, waits) in [(Said.waiting, true), (Said.idle, false), (asking, false), (subagent, false),
                              (Said.session(["type": "notLoaded"]), false), (["error": ["code": 1, "message": "no"]], false)] as [(J, Bool)] {
            let codex = try FakeCodex { try $0.serve(FakeCodex.Play(reads: [read])) }
            #expect(codex.waiting(among: [Self.session]) == (waits ? [Self.session] : []))
            let visit = codex.finish()
            #expect(visit.answers.isEmpty)
            #expect(visit.left)
            #expect(!visit.messages.contains { $0.contains("thread/resume") }, "it joins no session")
        }
    }

    /// No server, another home's, or one that never says: nothing waits, and
    /// what was heard before it fell silent stands.
    @Test func aServerThatSaysNothingHasNothingWaiting() throws {
        let nobody = try Layout()
        defer { nobody.remove() }
        #expect(CodexServer.waiting(
            among: [Self.session], codexHome: URL(fileURLWithPath: nobody.home), base: nobody.base) == [])
        let other = try FakeCodex { try $0.serve(FakeCodex.Play(home: "/somewhere/else")) }
        #expect(other.waiting(among: [Self.session]) == [])
        #expect(!other.finish().messages.contains { $0.contains("thread/read") })
        let silent = try FakeCodex { try $0.upgrade() }
        #expect(silent.waiting(among: [Self.session], limits: .init(seconds: 0.3)) == [])
        _ = silent.finish()
    }
}
