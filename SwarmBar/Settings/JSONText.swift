import Foundation

/// A JSON object read together with where each value sits in the text and
/// the order its keys were written in. JSONSerialization gives up both, so
/// a file read through it can only be written back whole, with its keys in
/// some other order. This is for changing one value in a file somebody else
/// wrote and leaving every other byte as it was.
struct JSONText {
    struct Node {
        enum Kind {
            case object([Member])
            case array([Node])
            case string
            /// A number, true, false or null.
            case other
        }

        /// Offsets into `bytes`, as every range here is.
        let range: Range<Int>
        let kind: Kind

        fileprivate var isObjectOrList: Bool {
            switch kind {
            case .object, .array: true
            case .string, .other: false
            }
        }
    }

    struct Member {
        /// The key a reader sees, any escapes undone, as UTF-8. Never a
        /// String: Swift calls two spellings of one accented letter equal,
        /// and the tools that read these files do not.
        let key: [UInt8]
        /// The key as written, quotes included.
        let keyRange: Range<Int>
        let value: Node

        var range: Range<Int> { keyRange.lowerBound..<value.range.upperBound }
    }

    struct Edit {
        let range: Range<Int>
        let text: [UInt8]

        init(_ range: Range<Int>, _ text: [UInt8] = []) {
            self.range = range
            self.text = text
        }
    }

    let bytes: [UInt8]
    let root: Node
    /// The root object's members.
    let members: [Member]
    /// The root as JSONSerialization reads it with every object made a list
    /// of its keys and values in turn.
    private let lists: Any

    /// The most the helper sends of a config (CONFIG_TEXT_MAX), and far past
    /// any real one. A host chooses what it reports as one, and every value
    /// here costs memory many times its size in the text.
    static let maxBytes = 256 * 1024
    /// Nor does a real one nest anywhere near this deep. What reads one by
    /// recursion has to fit in the 512 KB any thread but the first has, and
    /// written out indented, 256 KB nested a hundred deep came to 25 MB.
    static let maxDepth = 32

    /// Nil unless the text is one JSON object. JSONSerialization decides
    /// that, so what counts as JSON is what it always was: no comments, but
    /// a trailing comma is let by, as OpenCode does.
    ///
    /// It is never shown an object, though, only the lists Reader makes of
    /// them. It would put an object's keys in a table by a hash that anybody
    /// can work out, and a host chooses the keys: 256 KB of them picked to
    /// land in one place took a tenth of a second to read, each time.
    ///
    /// And nil for a text it could not write back. It reads -1e400 as minus
    /// infinity, and to write that it raises an exception that nothing in
    /// Swift can catch, so one such number on a host ended the app.
    init?(_ text: String) {
        guard text.utf8.count <= Self.maxBytes else { return nil }
        var reader = Reader(bytes: Array(text.utf8))
        guard let root = reader.object(), case .object(let members) = root.kind else { return nil }
        let trimmed = String(decoding: reader.lists, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lists = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
              JSONSerialization.isValidJSONObject(lists)
        else { return nil }
        bytes = reader.bytes
        self.root = root
        self.members = members
        self.lists = lists
    }

    /// The object as JSONSerialization reads it, with the same numbers and
    /// strings, but in Swift's own dictionaries, whose hash nobody can work
    /// out ahead. A key is as the file has it, where JSONSerialization drops
    /// a U+FEFF it opens with. Nil where two of an object's keys are one to
    /// Swift and two in the file (an accent composed in one and not in the
    /// other), since one of them would be lost.
    var object: [String: Any]? { Self.object(members, lists) }

    private static func object(_ members: [Member], _ lists: Any) -> [String: Any]? {
        guard let list = lists as? [Any], list.count == 2 * members.count else { return nil }
        var object = [String: Any](minimumCapacity: members.count)
        for (index, member) in members.enumerated() {
            let key = String(decoding: member.key, as: UTF8.self)
            guard let value = value(member.value, list[2 * index + 1]) else { return nil }
            if let place = object.index(forKey: key) {
                // Of a key written twice it takes the first.
                guard object.keys[place].utf8.elementsEqual(key.utf8) else { return nil }
            } else {
                object[key] = value
            }
        }
        return object
    }

    private static func value(_ node: Node, _ lists: Any) -> Any? {
        switch node.kind {
        case .object(let members): return object(members, lists)
        case .array(let nodes) where nodes.contains(where: \.isObjectOrList):
            guard let list = lists as? [Any], list.count == nodes.count else { return nil }
            var values: [Any] = []
            for (node, lists) in zip(nodes, list) {
                guard let value = value(node, lists) else { return nil }
                values.append(value)
            }
            return values
        case .array, .string, .other: return lists
        }
    }

    /// The text with each range replaced and every other byte as it was.
    /// The ranges never overlap.
    func replacing(_ edits: [Edit]) -> String {
        var result: [UInt8] = []
        var next = 0
        for edit in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += bytes[next..<edit.range.lowerBound]
            result += edit.text
            next = edit.range.upperBound
        }
        result += bytes[next...]
        return String(decoding: result, as: UTF8.self)
    }

    /// The whitespace that ends at `index`.
    func whitespace(before index: Int) -> Range<Int> {
        var start = index
        while start > 0, Self.isWhitespace(bytes[start - 1]) { start -= 1 }
        return start..<index
    }

    /// What a string literal says.
    func string(_ node: Node) -> String? {
        guard case .string = node.kind else { return nil }
        return String(decoding: Self.decoded(bytes[node.range]), as: UTF8.self)
    }

    /// Whether `node` is the same string, number, true, false or null as
    /// `other` in `file`, however a string is escaped. Never for an object
    /// or a list.
    func isSame(_ node: Node, as other: Node, in file: JSONText) -> Bool {
        let (mine, theirs) = (bytes[node.range], file.bytes[other.range])
        return switch (node.kind, other.kind) {
        case (.string, .string): Self.decoded(mine) == Self.decoded(theirs)
        case (.other, .other): mine.elementsEqual(theirs)
        default: false
        }
    }

    /// The text with a space for each comment, `//` or `/* */`, as readers
    /// that allow them take it. For looking at a file, never for writing one.
    static func withoutComments(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var kept: [UInt8] = []
        var at = 0
        var inString = false
        while at < bytes.count {
            let start = at
            switch (bytes[at], at + 1 < bytes.count ? bytes[at + 1] : 0) {
            case (UInt8(ascii: "\\"), _) where inString:
                at += 2
            case (UInt8(ascii: "\""), _):
                inString.toggle()
                at += 1
            case (UInt8(ascii: "/"), UInt8(ascii: "/")) where !inString:
                while at < bytes.count, bytes[at] != UInt8(ascii: "\n"), bytes[at] != UInt8(ascii: "\r") { at += 1 }
                kept.append(UInt8(ascii: " "))
                continue
            case (UInt8(ascii: "/"), UInt8(ascii: "*")) where !inString:
                at += 3
                while at < bytes.count, bytes[at - 1] != UInt8(ascii: "*") || bytes[at] != UInt8(ascii: "/") { at += 1 }
                at += 1
                kept.append(UInt8(ascii: " "))
                continue
            default:
                at += 1
            }
            kept += bytes[start..<min(at, bytes.count)]
        }
        return String(decoding: kept, as: UTF8.self)
    }

    /// `value` as a JSON string literal.
    static func literal(_ value: String) -> [UInt8] {
        let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map(Array.init) ?? Array("\"\"".utf8)
    }

    /// What a string literal's bytes say, as UTF-8. An escape that is none
    /// says nothing in particular: JSONSerialization refuses the text.
    private static func decoded(_ literal: ArraySlice<UInt8>) -> [UInt8] {
        let inside = literal.dropFirst().dropLast()
        guard inside.contains(UInt8(ascii: "\\")) else { return Array(inside) }
        var units: [UInt16] = []
        var rest = String(decoding: inside, as: UTF8.self).utf16[...]
        while let unit = rest.popFirst() {
            guard unit == UInt16(UInt8(ascii: "\\")), let escape = rest.popFirst() else {
                units.append(unit)
                continue
            }
            switch UInt8(truncatingIfNeeded: escape) {
            case UInt8(ascii: "b"): units.append(0x08)
            case UInt8(ascii: "f"): units.append(0x0C)
            case UInt8(ascii: "n"): units.append(0x0A)
            case UInt8(ascii: "r"): units.append(0x0D)
            case UInt8(ascii: "t"): units.append(0x09)
            case UInt8(ascii: "u"):
                units.append(UInt16(String(decoding: rest.prefix(4), as: UTF16.self), radix: 16) ?? 0xFFFD)
                rest = rest.dropFirst(4)
            default: units.append(escape)
            }
        }
        return Array(String(decoding: units, as: UTF16.self).utf8)
    }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
            || byte == UInt8(ascii: "\t")
    }

    /// Finds the values in a text, in one pass. It checks how objects and
    /// lists are put together and leaves every string, number and word to
    /// JSONSerialization, which reads `lists` after it, so a text counts
    /// only where the two agree. Every character that matters is ASCII, and
    /// no byte of a longer UTF-8 sequence is, so bytes are enough.
    private struct Reader {
        let bytes: [UInt8]
        /// The text with `[` and `]` for the braces of each object and a
        /// comma for each colon: the same values, one place each.
        private(set) var lists: [UInt8]
        var at = 0
        private var depth = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
            lists = bytes
        }

        /// The object that is the whole text, whatever leads up to it. Not
        /// one in a list, which is the one thing that could lead up to it
        /// and still be JSON.
        mutating func object() -> Node? {
            guard let open = bytes.firstIndex(of: UInt8(ascii: "{")),
                  !bytes[..<open].contains(UInt8(ascii: "["))
            else { return nil }
            at = open
            return value()
        }

        private mutating func value() -> Node? {
            guard at < bytes.count else { return nil }
            let start = at
            switch bytes[at] {
            case UInt8(ascii: "{"):
                lists[at] = UInt8(ascii: "[")
                var members: [Member] = []
                let closed = items(until: UInt8(ascii: "}")) { reader in
                    guard let member = reader.member() else { return false }
                    members.append(member)
                    return true
                }
                return closed ? Node(range: start..<at, kind: .object(members)) : nil
            case UInt8(ascii: "["):
                var elements: [Node] = []
                let closed = items(until: UInt8(ascii: "]")) { reader in
                    guard let element = reader.value() else { return false }
                    elements.append(element)
                    return true
                }
                return closed ? Node(range: start..<at, kind: .array(elements)) : nil
            case UInt8(ascii: "\""):
                return string().map { Node(range: $0, kind: .string) }
            default:
                while at < bytes.count, !JSONText.isWhitespace(bytes[at]), !Self.ends.contains(bytes[at]) { at += 1 }
                return at > start ? Node(range: start..<at, kind: .other) : nil
            }
        }

        private static let ends = Array(",]}".utf8)

        /// A bracket's items and its closing `end`, one comma between each
        /// and perhaps one after the last.
        private mutating func items(until end: UInt8, read: (inout Reader) -> Bool) -> Bool {
            depth += 1
            defer { depth -= 1 }
            guard depth <= JSONText.maxDepth else { return false }
            at += 1
            skipWhitespace()
            while at < bytes.count, bytes[at] != end {
                guard read(&self) else { return false }
                skipWhitespace()
                guard at < bytes.count, bytes[at] != end else { break }
                guard bytes[at] == UInt8(ascii: ",") else { return false }
                at += 1
                skipWhitespace()
            }
            guard at < bytes.count else { return false }
            lists[at] = UInt8(ascii: "]")
            at += 1
            return true
        }

        private mutating func member() -> Member? {
            guard bytes[at] == UInt8(ascii: "\""), let keyRange = string() else { return nil }
            skipWhitespace()
            guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { return nil }
            lists[at] = UInt8(ascii: ",")
            at += 1
            skipWhitespace()
            let key = JSONText.decoded(bytes[keyRange])
            // Keys are looked up and sorted, which one like that can't be.
            guard key.allSatisfy({ $0 < 0x80 }) || !String(decoding: key, as: UTF8.self).hasLongRunOfMarks
            else { return nil }
            return value().map { Member(key: key, keyRange: keyRange, value: $0) }
        }

        /// A string literal, quotes included.
        private mutating func string() -> Range<Int>? {
            let start = at
            at += 1
            while at < bytes.count {
                switch bytes[at] {
                case UInt8(ascii: "\\"):
                    at += 2
                case UInt8(ascii: "\""):
                    at += 1
                    return start..<at
                default:
                    at += 1
                }
            }
            return nil
        }

        private mutating func skipWhitespace() {
            while at < bytes.count, JSONText.isWhitespace(bytes[at]) { at += 1 }
        }
    }
}

extension String {
    /// Whether it holds more combining marks in a row than any text does.
    ///
    /// To compare two strings, look one up, sort them or tell where a
    /// Character ends, Swift and Foundation put each such run in order, at a
    /// cost that grows with the square of its length. A key or a line of
    /// 256 KB of them, which a host can send, took seconds each time.
    var hasLongRunOfMarks: Bool {
        guard utf8.contains(where: { $0 >= 0x80 }) else { return false }
        var marks = 0
        return unicodeScalars.contains { scalar in
            marks = StrictJSONObject.isMark(scalar) ? marks + 1 : 0
            return marks > StrictJSONObject.maxMarks
        }
    }
}
