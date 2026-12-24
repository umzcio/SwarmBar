import Foundation

/// One line of a Codex rollout, as the record it holds.
///
/// Whoever owns a home writes its rollouts, and some JSON costs far more to
/// read than to hold. A pass can stop only between one read and the next, so
/// the budget it has (CodexCellLedger.Budget) says nothing of a single
/// record:
///
/// - JSONSerialization recurses, and gives up only past 512 levels, which is
///   more than the stack of a task holds. A rollout of three kilobytes ended
///   the app at every poll of its host.
/// - Swift puts text in a normal form to compare or hash it, and sorting a
///   run of combining marks for that takes the square of its length. A
///   quarter of a megabyte of them where a record gives its type took ten
///   seconds.
/// - The parser keeps an object's names in a table hashed the same way in
///   every process, so names can be made that all fall in one slot, and each
///   is compared with every one before it.
///
/// So each line is looked through once before anything is made of it, and one
/// holding any of these is not read. It is then what any line that cannot be
/// read is to CodexSessionParser and CodexCellLedger: one that may hold a
/// call that is waiting. Nothing Codex writes comes near the limits.
enum CodexRecord {
    /// How deep a record may nest.
    nonisolated static let maxDepth = 128
    /// How many names one object in it may have. That many that collide take
    /// some fifteen milliseconds, and the longest result of a tool that Codex
    /// keeps, 64 KB, has room for no more unless its entries are tiny.
    nonisolated static let maxNames = 2_000
    /// How many combining marks may follow one another. Real text has a few
    /// to a letter, and text written to look broken a few dozen.
    nonisolated static let maxMarks = 100

    /// The lines of `text`, empty ones left out. Split as bytes: as text the
    /// look for a newline goes a whole character at a time, and one may be
    /// as long as the text.
    nonisolated static func lines(of text: String) -> [Substring] {
        text.utf8.split(separator: UInt8(ascii: "\n")).map { Substring($0) }
    }

    /// `line` as the object it is, or nil when it is none or is not read.
    nonisolated static func parse(_ line: Substring) -> [String: Any]? {
        var line = line
        return line.withUTF8 { parse(UnsafeRawBufferPointer($0)) }
    }

    nonisolated static func parse(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = line.baseAddress, isObject(line), costsWhatItHolds(line) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: base, count: line.count))) as? [String: Any]
    }

    /// Having the parser refuse a line takes longer than reading a short
    /// one, and a window can hold two million that are no object.
    private nonisolated static func isObject(_ line: UnsafeRawBufferPointer) -> Bool {
        line.first { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") } == UInt8(ascii: "{")
    }

    private nonisolated static func costsWhatItHolds(_ line: UnsafeRawBufferPointer) -> Bool {
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: maxDepth) { names in
            // Each object and list still open has its count of names here.
            var depth = 0
            var inString = false
            var marks = 0
            var index = 0
            while index < line.count {
                let byte = line[index]
                index += 1
                // Never in a rollout, and how JSON in UTF-16 shows, which the
                // parser takes and this would read as something else.
                if byte == 0 { return false }
                guard inString else {
                    switch byte {
                    case UInt8(ascii: "\""):
                        inString = true
                        marks = 0
                    case UInt8(ascii: "{"), UInt8(ascii: "["):
                        guard depth < maxDepth else { return false }
                        names[depth] = 0
                        depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"):
                        guard depth > 0 else { return false }
                        depth -= 1
                    case UInt8(ascii: ":"):
                        guard depth > 0, names[depth - 1] < maxNames else { return false }
                        names[depth - 1] += 1
                    default:
                        break
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""):
                    inString = false
                case UInt8(ascii: "\\"):
                    guard index < line.count else { return false }
                    let escape = line[index]
                    index += 1
                    guard escape == UInt8(ascii: "u") else {
                        marks = 0
                        continue
                    }
                    guard let unit = codeUnit(line, at: index) else { return false }
                    index += 4
                    // Codex writes nothing outside ASCII as an escape, so
                    // what one stands for up there need not be looked up.
                    marks = unit < 0x300 ? 0 : marks + 1
                case 0..<0x80:
                    marks = 0
                default:
                    guard let (scalar, length) = scalar(line, at: index - 1) else { return false }
                    index += length - 1
                    marks = isMark(scalar) ? marks + 1 : 0
                }
                guard marks <= maxMarks else { return false }
            }
            return true
        }
    }

    /// The four digits of a `\u` escape.
    private nonisolated static func codeUnit(_ line: UnsafeRawBufferPointer, at index: Int) -> UInt32? {
        guard index + 4 <= line.count else { return nil }
        var unit: UInt32 = 0
        for digit in line[index..<index + 4] {
            switch digit {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): unit = unit << 4 | UInt32(digit - 0x30)
            case UInt8(ascii: "a")...UInt8(ascii: "f"): unit = unit << 4 | UInt32(digit - 0x57)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): unit = unit << 4 | UInt32(digit - 0x37)
            default: return nil
            }
        }
        return unit
    }

    /// The scalar outside ASCII whose UTF-8 starts at `index`, and how many
    /// bytes it takes.
    private nonisolated static func scalar(
        _ line: UnsafeRawBufferPointer, at index: Int
    ) -> (Unicode.Scalar, length: Int)? {
        let lead = UInt32(line[index])
        let length: Int, top: UInt32
        switch lead {
        case 0xC2...0xDF: (length, top) = (2, lead & 0x1F)
        case 0xE0...0xEF: (length, top) = (3, lead & 0x0F)
        case 0xF0...0xF4: (length, top) = (4, lead & 0x07)
        default: return nil
        }
        guard index + length <= line.count else { return nil }
        var value = top
        for byte in line[(index + 1)..<(index + length)] {
            guard byte & 0xC0 == 0x80 else { return nil }
            value = value << 6 | UInt32(byte & 0x3F)
        }
        return Unicode.Scalar(value).map { ($0, length) }
    }

    /// By category and not by combining class: a few marks have no class and
    /// become two that do.
    private nonisolated static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value >= 0x300 else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }
}
