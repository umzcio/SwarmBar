import Foundation

/// What agy asks a person about a call: what its gate draws of it, and what
/// its own record of the request names.
///
/// The call is in a waiting step's metadata, and the row shows that. The
/// request is in the step's payload, the whole step as a protobuf, whose
/// field 56 agy sets in the same write that makes the step wait:
///
///     56 { 21 permission   { 1 { 1 action, 2 target }, ... } }
///     56 { 22 ask_question { 1 { 1 question, 2 { 2 option } ..., 3 is_multi_select } ... } }
///
/// Of some four hundred answered requests in real databases all but one name
/// what their call does, so where the two differ SwarmBar does not know what
/// it is looking at. None was caught while its step still waited. One that is
/// not there therefore says nothing, and the call stands by itself.
enum AntigravityRequest {
    private typealias Bytes = ArraySlice<UInt8>

    /// The tools whose gate draws what the call acts on: the argument that
    /// holds it, and agy's word for the kind of access.
    private nonisolated static let accesses: [String: (action: String, argument: String)] = [
        "run_command": ("command", "CommandLine"),
        "read_file": ("read_file", "Path"),
        "view_file": ("read_file", "AbsolutePath"),
        "list_dir": ("read_file", "DirectoryPath"),
        "write_file": ("write_file", "Path"),
        "write_to_file": ("write_file", "TargetFile"),
        "edit_file": ("write_file", "Path"),
        "read_url_content": ("read_url", "Url"),
    ]

    /// What agy's gate must draw for `call`. `.other` where it leaves some of
    /// it out: any other tool's arguments, and the lines of a file that an
    /// edit does not touch.
    nonisolated static func drawn(for call: AntigravityConversation.Frame) -> AgyPromptScreen.Request {
        func text(_ name: String) -> String? { argument(name, in: call.arguments) as? String }
        let tool = call.tool ?? ""
        guard let access = accesses[tool], let target = text(access.argument) else { return .other(tool) }
        switch (access.action, tool) {
        case ("command", _): return .command(target)
        case ("read_file", _): return .fileRead(path: target)
        case ("read_url", _): return .url(target)
        case (_, "write_file"): return text("Content").map { .create(path: target, content: $0) } ?? .other(tool)
        case (_, "write_to_file"): return text("CodeContent").map { .create(path: target, content: $0) } ?? .other(tool)
        default: return .other(tool)
        }
    }

    /// The argument agy reads as `name`, whatever case the model gave it. At
    /// most one is: two spellings of a name make a call unreadable.
    nonisolated static func argument(_ name: String, in arguments: [String: Any]) -> Any? {
        if let value = arguments[name] { return value }
        let folded = StrictJSONObject.caseFolded(name)
        return arguments.first { StrictJSONObject.caseFolded($0.key) == folded }?.value
    }

    // MARK: - The record of it

    private struct Unreadable: Error {}

    /// Whether the request in `payload` is about `call`, which its gate
    /// draws as `drawn`, and about nothing more. One that is not there is not
    /// against it, and one that cannot be read is.
    nonisolated static func isAbout(
        _ call: AntigravityConversation.Frame, drawn: AgyPromptScreen.Request, in payload: Data
    ) -> Bool {
        do {
            guard let request = try only(56, in: Bytes(payload)) else { return true }
            var kind: (number: Int, bytes: Bytes)?
            try fields(of: request) { number, bytes, _ in
                guard kind == nil, let bytes else { throw Unreadable() }
                kind = (number, bytes)
            }
            guard let kind else { return false }
            if case .question(let text, let options) = drawn {
                return try kind.number == 22 && asks(kind.bytes, text, options)
            }
            return try kind.number == 21 && permits(kind.bytes, call)
        } catch {
            return false
        }
    }

    /// Whether a request for permission is for `call` alone.
    private nonisolated static func permits(
        _ permission: Bytes, _ call: AntigravityConversation.Frame
    ) throws -> Bool {
        var resource: Bytes?
        try fields(of: permission) { number, bytes, _ in
            switch number {
            case 1:
                guard resource == nil, let bytes else { throw Unreadable() }
                resource = bytes
            case 8:
                // Which answers there are, as numbers. Without 1, which is
                // "once", the least that Approve allows is more than this.
                guard bytes?.contains(1) == true else { throw Unreadable() }
            case 2...9:
                // Why it asks, and what an answer for good would allow.
                break
            default:
                // 10 to 13 have one answer cover a task, a workflow or a
                // stretch of time, and what a later agy adds nobody knows.
                throw Unreadable()
            }
        }
        guard let resource, let action = try only(1, in: resource), let target = try only(2, in: resource)
        else { return false }
        return names(call, action, target)
    }

    /// Whether `action` on `target` is what `call` does, in agy's words for
    /// it. Both compared by their bytes. That is how a system tells two files
    /// apart, and String is not. And what a payload holds is for whoever owns
    /// the home to say, up to megabytes of it, which as text can take minutes
    /// to compare with one word (BoundedRead.name) while every other home of
    /// the host waits.
    private nonisolated static func names(
        _ call: AntigravityConversation.Frame, _ action: Bytes, _ target: Bytes
    ) -> Bool {
        func argument(_ name: String) -> String? { self.argument(name, in: call.arguments) as? String }
        func isAction(_ name: String) -> Bool { name.utf8.elementsEqual(action) }
        let tool = call.tool ?? ""
        if let access = accesses[tool] {
            guard isAction(access.action), let value = argument(access.argument) else { return false }
            // For a page agy asks about its site.
            let asked = access.action == "read_url" ? URLComponents(string: value)?.host?.lowercased() : value
            return asked?.utf8.elementsEqual(target) == true
        }
        guard isAction("mcp") else { return isAction("custom") && "tool:\(tool)".utf8.elementsEqual(target) }
        // A server's tool is <server>/<tool> to the person and either
        // mcp_<server>_<tool> to the model or two arguments of a call that
        // reaches them all.
        let name = tool == "call_mcp_tool" ? "mcp/\(argument("ServerName") ?? "")/\(argument("ToolName") ?? "")" : tool
        func words(_ text: some Sequence<UInt8>) -> [[UInt8]] {
            text.split { !(0x30...0x39).contains($0) && !(0x61...0x7A).contains($0 | 0x20) && $0 < 0x80 }.map(Array.init)
        }
        return words(name.utf8) == words("mcp/".utf8 + Array(target))
    }

    /// Whether what is asked is this one question, whose answer is one of
    /// these options, and nobody has answered it yet.
    private nonisolated static func asks(_ request: Bytes, _ text: String, _ options: [String]) throws -> Bool {
        guard let question = try only(1, in: request) else { return false }
        var asked: Bytes?
        var isSame = true
        var left = options[...]
        try fields(of: question) { number, bytes, _ in
            switch (number, bytes) {
            case (1, let bytes?) where asked == nil:
                asked = bytes
            case (2, let bytes?):
                let option = try only(2, in: bytes) ?? []
                if left.popFirst()?.utf8.elementsEqual(option) != true { isSame = false }
            default:
                // It takes several options, or has its answer.
                throw Unreadable()
            }
        }
        return isSame && left.isEmpty && asked?.elementsEqual(text.utf8) == true
    }

    /// Since when a step is in the state it is in, by the list of its states
    /// that agy keeps in its metadata and writes with the state itself:
    ///
    ///     26 { 1 { 1 status, 2 { 1 seconds, 2 nanoseconds } } ... }
    ///
    /// Nil where there is no such list, or none that can be read.
    nonisolated static func lastChange(in metadata: Data) -> Date? {
        var last: Bytes?
        var seconds: UInt64 = 0, nanoseconds: UInt64 = 0
        do {
            guard let states = try only(26, in: Bytes(metadata)) else { return nil }
            try fields(of: states) { number, bytes, _ in
                if number == 1 { last = bytes }
            }
            guard let last, let time = try only(2, in: last) else { return nil }
            try fields(of: time) { number, _, value in
                if number == 1 { seconds = value } else if number == 2 { nanoseconds = value }
            }
        } catch {
            return nil
        }
        return PlausibleDate.epoch(Double(seconds) + Double(nanoseconds) / 1_000_000_000)
    }

    // MARK: - Protobuf

    /// The bytes of the one field `wanted` of a message, nil when it has
    /// none. Two of them have no one reading.
    private nonisolated static func only(_ wanted: Int, in message: Bytes) throws -> Bytes? {
        var found: Bytes?
        try fields(of: message) { number, bytes, _ in
            guard number == wanted else { return }
            guard found == nil, let bytes else { throw Unreadable() }
            found = bytes
        }
        return found
    }

    /// Hands over the fields of a message in order: the number of each, and
    /// its bytes, or for one that is a number itself nil and its value.
    private nonisolated static func fields(of message: Bytes, _ take: (Int, Bytes?, UInt64) throws -> Void) throws {
        var rest = message
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 64, by: 7) {
                guard let byte = rest.popFirst() else { break }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
            }
            throw Unreadable()
        }
        while !rest.isEmpty {
            let tag = try varint(), number = Int(tag >> 3)
            let length: UInt64
            switch tag & 7 {
            case 0:
                try take(number, nil, try varint())
                continue
            case 1: length = 8
            case 2: length = try varint()
            case 5: length = 4
            default: throw Unreadable()
            }
            guard length <= UInt64(rest.count) else { throw Unreadable() }
            let bytes = rest.prefix(Int(length))
            rest = rest.dropFirst(Int(length))
            try take(number, tag & 7 == 2 ? bytes : nil, 0)
        }
    }
}
