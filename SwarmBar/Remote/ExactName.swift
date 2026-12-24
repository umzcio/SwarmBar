import Foundation

/// A name or a path exactly as it was given, which is another one only when
/// every byte is the same. That is how a host tells its accounts and its
/// files apart.
///
/// Two Strings are equal when they read the same, however the accents in
/// them are put together. To tell, Swift works through all of both, each
/// time two are compared, one is looked up in a table or a list is put in
/// order. A host decides what it calls things and how many of them a reply
/// names: a few megabytes of names, no longer than any may be, kept the main
/// actor busy for forty seconds.
struct ExactName: Hashable, Comparable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (one: ExactName, other: ExactName) -> Bool {
        one.text.utf8.count == other.text.utf8.count && order(one, other) == 0
    }

    static func < (one: ExactName, other: ExactName) -> Bool { order(one, other) < 0 }

    func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    /// As memcmp has it: below zero when `one` comes first. Bytes of UTF-8
    /// come in the order of the characters they spell.
    private static func order(_ one: ExactName, _ other: ExactName) -> Int {
        var one = one.text, other = other.text
        return one.withUTF8 { one in
            other.withUTF8 { other in
                let shared = min(one.count, other.count)
                let difference = shared == 0 ? 0 : Int(memcmp(one.baseAddress!, other.baseAddress!, shared))
                return difference == 0 ? one.count - other.count : difference
            }
        }
    }
}
