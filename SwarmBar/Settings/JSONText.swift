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

    /// Far past any real config. A host chooses what it reports as one, and
    /// every value here costs memory many times its size in the text.
    static let maxBytes = 4 * 1024 * 1024

    /// Nil unless the text is one JSON object. JSONSerialization decides
    /// that, so what counts as JSON is what it always was: no comments, but
    /// a trailing comma is let by, as OpenCode does. It also refuses
    /// anything nested past 512 levels, which bounds the recursion here.
    init?(_ text: String) {
        guard text.utf8.count <= Self.maxBytes else { return nil }
        let trimmed = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard (try? JSONSerialization.jsonObject(with: trimmed)) is [String: Any] else { return nil }
        var reader = Reader(bytes: Array(text.utf8))
        guard let root = reader.object(), case .object(let members) = root.kind else { return nil }
        bytes = reader.bytes
        self.root = root
        self.members = members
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

    /// `node`'s text with each object's members in the order `other`'s
    /// counterpart has them. Only what the two share moves, and only among
    /// the places it holds already, so a member `other` never had stays
    /// where it is and every value stays what it is. An object that
    /// repeats a key on either side has no one order, and is left alone.
    func text(of node: Node, inOrderOf other: Node) -> [UInt8] {
        guard case .object(let mine) = node.kind, case .object(let theirs) = other.kind
        else { return Array(bytes[node.range]) }
        let places = Dictionary(zip(mine.map(\.key), mine.indices), uniquingKeysWith: { first, _ in first })
        let counterparts = Dictionary(theirs.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        guard places.count == mine.count, counterparts.count == theirs.count
        else { return Array(bytes[node.range]) }
        var shared = theirs.compactMap { places[$0.key] }.makeIterator()
        var text: [UInt8] = []
        var next = node.range.lowerBound
        for member in mine {
            text += bytes[next..<member.range.lowerBound]
            next = member.range.upperBound
            if counterparts[member.key] != nil, let place = shared.next(),
               let counterpart = counterparts[mine[place].key] {
                let moved = mine[place]
                text += bytes[moved.range.lowerBound..<moved.value.range.lowerBound]
                text += self.text(of: moved.value, inOrderOf: counterpart)
            } else {
                text += bytes[member.range]
            }
        }
        return text + bytes[next..<node.range.upperBound]
    }

    /// Whether this and `other` say the same thing in the same order,
    /// however either is spaced, escaped or spells its numbers.
    func matches(_ other: JSONText) -> Bool {
        matches(root, other, other.root)
    }

    private func matches(_ mine: Node, _ other: JSONText, _ theirs: Node) -> Bool {
        let (raw, otherRaw) = (bytes[mine.range], other.bytes[theirs.range])
        switch (mine.kind, theirs.kind) {
        case (.object(let mine), .object(let theirs)):
            return mine.count == theirs.count && zip(mine, theirs).allSatisfy {
                $0.key == $1.key && matches($0.value, other, $1.value)
            }
        case (.array(let mine), .array(let theirs)):
            return mine.count == theirs.count && zip(mine, theirs).allSatisfy { matches($0, other, $1) }
        case (.string, .string):
            return raw == otherRaw || Self.decoded(raw) == Self.decoded(otherRaw)
        case (.other, .other):
            if raw == otherRaw { return true }
            guard let number = Double(String(decoding: raw, as: UTF8.self)) else { return false }
            return number == Double(String(decoding: otherRaw, as: UTF8.self))
        default:
            return false
        }
    }

    /// `value` as a JSON string literal.
    static func literal(_ value: String) -> [UInt8] {
        let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map(Array.init) ?? Array("\"\"".utf8)
    }

    /// What a string literal's bytes say, as UTF-8. The escapes are ones
    /// JSONSerialization has already accepted.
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

    /// Finds the values in text JSONSerialization has already accepted, in
    /// one pass. Anything it does not expect still ends the read, so the two
    /// have to agree. Every character that matters is ASCII, and no byte of
    /// a longer UTF-8 sequence is, so bytes are enough.
    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        /// The object that is the whole text, whatever leads up to it.
        mutating func object() -> Node? {
            guard let open = bytes.firstIndex(of: UInt8(ascii: "{")) else { return nil }
            at = open
            return value()
        }

        private mutating func value() -> Node? {
            guard at < bytes.count else { return nil }
            let start = at
            switch bytes[at] {
            case UInt8(ascii: "{"):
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
            at += 1
            return true
        }

        private mutating func member() -> Member? {
            guard bytes[at] == UInt8(ascii: "\""), let keyRange = string() else { return nil }
            skipWhitespace()
            guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { return nil }
            at += 1
            skipWhitespace()
            return value().map { Member(key: JSONText.decoded(bytes[keyRange]), keyRange: keyRange, value: $0) }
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
