import Foundation

/// A JSON object read out of text that something else wrote, for an
/// approval row to show. Stricter than JSONSerialization alone, because the
/// text is read by two parsers that must agree on what it says: the agent
/// that acts on it and SwarmBar that shows it.
enum StrictJSONObject {
    /// A JSON object starting exactly at `start` (after whitespace), with
    /// where it ends. Refused when any object in it, at any depth, gives a
    /// name twice: JSONSerialization keeps the first of the two values
    /// without a word, JavaScript and Go keep the last, and the row would
    /// show one call while Approve allowed the other. An escaped name is
    /// compared as it reads, since `"c\u006dd"` is `cmd` to both. At the top
    /// level, where the names are the tool's own arguments, one written
    /// with an escape is refused outright; nested data may hold one.
    /// `__proto__` is refused too, since in a JavaScript literal it sets
    /// the prototype rather than naming a field.
    ///
    /// `ignoringCase` is for text whose reader matches names whatever their
    /// case, and takes two spellings of one for a repeat (`caseFolded`).
    ///
    /// Scanned scalar by scalar, never by Character. Both parsers read a
    /// quote wherever a U+0022 scalar is, but a quote fused into one
    /// grapheme with a combining mark after it (U+0301, U+200D) or a
    /// prepending scalar before it (U+0600) is a Character that is not a
    /// quote. A Character scan then loses track of which text is inside a
    /// string, and keys in between are never checked. Every character
    /// that matters here is ASCII, so a scalar is exactly what both
    /// parsers see. `end` is a scalar boundary and need not be a Character
    /// boundary: read what follows through `unicodeScalars`.
    ///
    /// `checkingKeys: false` keeps the scalar scan and drops the key rules,
    /// for text that is only ever context (a summary), never the request.
    nonisolated static func parse(
        in text: String, from start: String.Index, checkingKeys: Bool = true, ignoringCase: Bool = false
    ) -> (object: [String: Any], end: String.Index)? {
        let scalars = text.unicodeScalars
        guard let open = scalars[start...].firstIndex(where: { !$0.properties.isWhitespace }),
              scalars[open] == "{",
              let scan = scan(
                scalars[open...], maxDepth: maxDepth, checkingKeys: checkingKeys, ignoringCase: ignoringCase),
              let object = read(scalars[open..<scan.end], scan) as? [String: Any]
        else { return nil }
        return (object, scan.end)
    }

    /// JSON text that an agent, or an account on a watched host, wrote, as
    /// JSONSerialization reads it with every string whole (`read`). Nil for
    /// text that is not JSON, and for text that would cost far more than
    /// its size to parse or to use (`scan`).
    nonisolated static func parsed(_ data: Data) -> Any? {
        String(data: data, encoding: .utf8).flatMap { parsed($0[...]) }
    }

    nonisolated static func parsed(_ text: Substring) -> Any? {
        scan(text.unicodeScalars, maxDepth: maxParsedDepth, checkingKeys: false)
            .flatMap { read(text.unicodeScalars, $0) }
    }

    private struct Scan {
        /// Just past the object or list.
        let end: String.Index
        /// Where a string opens with a U+FEFF.
        let marked: [String.Index]
    }

    /// One pass over an object or a list, before anything is built from it:
    /// where it ends, or nil where a name in it breaks the key rules or it
    /// is not safe to parse. Text written to do harm, a few KB of it, once
    /// ended the app, or held up everyone whose sessions are read after it:
    ///
    /// - Nested deep enough, text ran the parser out of stack. It recurses
    ///   and gives up only past 512 levels, but the 512 KB that a dispatch
    ///   queue or a task has are gone some 40 levels before that, and the
    ///   app with them.
    /// - A long run of combining marks, in a name or a value. Swift puts a
    ///   String in its normal form to hash or compare it, which sorts each
    ///   run at a cost that grows with its square: half a megabyte of marks
    ///   on one letter took half a minute.
    /// - Many names in one object. The parser's dictionary hashes a name by
    ///   at most 96 of its characters, the same way in every process, so
    ///   names can be made that all collide, and each is compared with
    ///   every one before it.
    ///
    /// Nothing an agent or a tool writes comes near any of these limits.
    private nonisolated static func scan(
        _ scalars: Substring.UnicodeScalarView, maxDepth: Int, checkingKeys: Bool, ignoringCase: Bool = false
    ) -> Scan? {
        // The names met so far in each object and list still open, outermost
        // first. Compared as Strings, which match by canonical equivalence:
        // a superset of scalar equality, so two keys that differ only in
        // normalization are refused too rather than left to the bridge
        // into a Swift dictionary to pick between.
        var names: [(count: Int, seen: Set<String>)] = []
        var marked: [String.Index] = []
        // The string being read, or the last one that was: its text runs
        // from just past the quote that opened it to the one that closed it.
        var inString = false
        var hasEscape = false
        var stringStart = scalars.startIndex
        var stringEnd = stringStart
        var marks = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let here = index
            let scalar = scalars[here]
            index = scalars.index(after: here)
            // Never in JSON, and how text in another encoding shows, which
            // the parser would take and this would read as something else.
            guard scalar != "\0" else { return nil }
            if inString {
                guard scalar != "\"" else {
                    inString = false
                    stringEnd = here
                    continue
                }
                var said = scalar
                if scalar == "\\" {
                    guard let escaped = escaped(in: scalars, at: &index) else { return nil }
                    said = escaped
                    hasEscape = true
                }
                if here == stringStart, said == "\u{FEFF}" { marked.append(here) }
                marks = isMark(said) ? marks + 1 : 0
                guard marks <= maxMarks else { return nil }
                continue
            }
            switch scalar {
            case "\"":
                inString = true
                hasEscape = false
                stringStart = index
                marks = 0
            case "{", "[":
                guard names.count < maxDepth else { return nil }
                names.append((0, []))
            case "}", "]":
                guard names.popLast() != nil else { return nil }
                if names.isEmpty { return Scan(end: index, marked: marked) }
            case ":":
                // The string before a colon is a name.
                guard let last = names.indices.last, names[last].count < maxNames else { return nil }
                names[last].count += 1
                guard checkingKeys else { continue }
                let written = scalars[stringStart..<stringEnd]
                guard !hasEscape || names.count > 1,
                      let key = hasEscape ? unescaped(written) : String(written),
                      key != "__proto__",
                      names[last].seen.insert(ignoringCase ? caseFolded(key) : key).inserted
                else { return nil }
            default:
                continue
            }
        }
        return nil
    }

    /// Scanned text as JSONSerialization reads it, but with every string as
    /// it was written. The parser drops a U+FEFF that opens a string, so
    /// one is given twice there. A name after the mark and the same name
    /// without it are two arguments to the agent and were one to the
    /// parser, which kept the first: the row showed a decoy, and Approve
    /// released the other. A command after a mark does not run as the same
    /// command without it, which is what the row showed.
    private nonisolated static func read(_ scalars: Substring.UnicodeScalarView, _ scan: Scan) -> Any? {
        var text = ""
        var copied = scalars.startIndex
        for mark in scan.marked {
            text += Substring(scalars[copied..<mark]) + "\u{FEFF}"
            copied = mark
        }
        text += Substring(scalars[copied...])
        return try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    /// What a string written with escapes says, or nil when JSON allows no
    /// such string.
    private nonisolated static func unescaped(_ written: Substring.UnicodeScalarView) -> String? {
        var said = String.UnicodeScalarView()
        var index = written.startIndex
        while index < written.endIndex {
            let scalar = written[index]
            index = written.index(after: index)
            guard let next = scalar == "\\" ? escaped(in: written, at: &index) : scalar else { return nil }
            said.append(next)
        }
        return String(said)
    }

    /// What an escape stands for, its backslash just before `index`, which
    /// moves past it. Nil for one JSON does not allow, half of a surrogate
    /// pair among them.
    private nonisolated static func escaped(
        in scalars: Substring.UnicodeScalarView, at index: inout String.Index
    ) -> Unicode.Scalar? {
        func next() -> Unicode.Scalar? {
            guard index < scalars.endIndex else { return nil }
            defer { index = scalars.index(after: index) }
            return scalars[index]
        }
        func codeUnit() -> UInt32? {
            var unit: UInt32 = 0
            for _ in 0..<4 {
                guard let digit = next() else { return nil }
                switch digit {
                case "0"..."9": unit = unit << 4 | (digit.value - 0x30)
                case "a"..."f": unit = unit << 4 | (digit.value - 0x57)
                case "A"..."F": unit = unit << 4 | (digit.value - 0x37)
                default: return nil
                }
            }
            return unit
        }
        switch next() {
        case "\"": return "\""
        case "\\": return "\\"
        case "/": return "/"
        case "b": return "\u{8}"
        case "f": return "\u{C}"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "u":
            guard let unit = codeUnit() else { return nil }
            guard (0xD800...0xDBFF).contains(unit) else { return Unicode.Scalar(unit) }
            guard next() == "\\", next() == "u", let low = codeUnit(), (0xDC00...0xDFFF).contains(low)
            else { return nil }
            return Unicode.Scalar(0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00))
        default: return nil
        }
    }

    /// Whether a scalar is a combining mark. By category, not by combining
    /// class: a few marks have no class and become two that do.
    private nonisolated static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value >= 0x300 else { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// A name in the form every spelling of it in another letter case
    /// shares. Go's decoder matches a struct's fields by Unicode's simple
    /// case folding, under which the long s is an "s" and the Kelvin sign a
    /// "k", so lowercasing alone misses pairs it takes for one name. Down,
    /// up and down again misses none of them; the few extra it equates
    /// ("ß" with "ss") can only refuse more.
    nonisolated static func caseFolded(_ name: String) -> String {
        name.lowercased().uppercased().lowercased()
    }

    /// The deepest a call's arguments may nest and still be read. Nothing a
    /// tool takes comes near it. Describing an argument for the row writes
    /// it back as JSON, which recurses, and on the small stack of the
    /// threads discovery runs on, a call nested some 150 objects deep
    /// overflowed it and took the whole app down.
    nonisolated static let maxDepth = 64

    /// The deepest any text may nest and be parsed at all. Past `maxDepth`,
    /// so a call a little too deep to show still gets a row that says so.
    nonisolated static let maxParsedDepth = 128

    /// The most combining marks in a row, in any string. Real text has a few
    /// to a letter, and text written to look broken a few dozen.
    nonisolated static let maxMarks = 100

    /// The most names in one object, so that eight megabytes of names made
    /// to collide take about a second and not most of a minute.
    nonisolated static let maxNames = 2_000

    /// A tool call's arguments out of something `parsed` gave back, for an
    /// approval row to show, or nil when they cannot be shown whole:
    /// they are not an object, they nest past `maxDepth`, or two names of
    /// one object in them are the same key to a Swift dictionary.
    ///
    /// Swift compares Strings by canonical equivalence, so "K" and the
    /// Kelvin sign, or a composed and a decomposed "é", are one key.
    /// JSONSerialization keeps both, the tool receives both, and a cast to
    /// `[String: Any]` keeps one of the two values and drops the other
    /// without a word. The row then showed a decoy, and Approve released
    /// the value it never showed. So the parsed object is checked before
    /// it is cast, through NSDictionary, which compares names literally and
    /// still holds both. At every depth, since a nested object is printed as
    /// JSON, where the two names look the same.
    ///
    /// Names that differ only in letter case are two arguments here. The
    /// agents read this way (Claude Code, OpenCode and the Kimi family in
    /// JavaScript, Grok with serde) match names exactly, and the row lists
    /// both.
    nonisolated static func arguments(_ parsed: Any?) -> [String: Any]? {
        guard let arguments = parsed as? NSDictionary else { return nil }
        // A loop, for the same small stacks.
        var unread: [(value: Any, depth: Int)] = [(arguments, 1)]
        while let (value, depth) = unread.popLast() {
            let object = value as? NSDictionary, list = value as? NSArray
            guard object != nil || list != nil else { continue }
            guard depth <= maxDepth else { return nil }
            if let object {
                let names = Set(object.allKeys.compactMap { $0 as? String })
                guard names.count == object.count else { return nil }
            }
            unread += (object?.allValues ?? list?.map { $0 } ?? []).map { ($0, depth + 1) }
        }
        return arguments as? [String: Any]
    }

    /// A JavaScript object literal starting at `start`, read only where it
    /// means exactly what the same text means as JSON once each bare
    /// identifier key is quoted. Codex writes its code-mode calls this way
    /// (`{cmd:"make",sandbox_permissions:"require_escalated"}`).
    ///
    /// Outside strings only JSON's own punctuation, digits, the literals
    /// true, false and null, and a bare key directly after `{` or `,` are
    /// allowed, so a variable, a template or single-quoted string, a
    /// comment, a spread, a computed key or an escaped identifier is
    /// refused rather than guessed at. Strings are copied as written and
    /// left to the JSON parser, which refuses every escape JavaScript reads
    /// differently. The quoted text then goes through `parse`, whose key
    /// rules apply to bare keys too: `cmd` and `"cmd"` are one key twice,
    /// and a bare `__proto__` is refused as the quoted one is.
    ///
    /// `end` is where the literal ends in `text`, a scalar boundary.
    nonisolated static func parseJavaScriptLiteral(
        in text: String, from start: String.Index
    ) -> (object: [String: Any], end: String.Index)? {
        let scalars = text.unicodeScalars
        var index = start
        while index < scalars.endIndex, scalars[index].properties.isWhitespace {
            index = scalars.index(after: index)
        }
        guard index < scalars.endIndex, scalars[index] == "{" else { return nil }
        func isIdentifierStart(_ s: Unicode.Scalar) -> Bool {
            s.isASCII && (s.properties.isAlphabetic || s == "_" || s == "$")
        }
        func isIdentifierPart(_ s: Unicode.Scalar) -> Bool {
            isIdentifierStart(s) || ("0"..."9").contains(s)
        }
        let punctuation = Set<Unicode.Scalar>(["{", "}", "[", "]", ",", ":", "-", "+", "."])
        var json = String.UnicodeScalarView()
        var depth = 0
        var inString = false
        var escaped = false
        // True where a key may start: after `{` or `,`, whitespace aside.
        var keyPosition = false
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if inString {
                json.append(scalar)
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                } else if scalar == "\"" {
                    inString = false
                }
                index = scalars.index(after: index)
                continue
            }
            if scalar.properties.isWhitespace {
                json.append(scalar)
            } else if scalar == "\"" {
                inString = true
                keyPosition = false
                json.append(scalar)
            } else if (scalar == "e" || scalar == "E"),
                      let last = json.last, ("0"..."9").contains(last) || last == "." {
                // A number's exponent, left to the JSON parser to judge.
                json.append(scalar)
            } else if isIdentifierStart(scalar) {
                var end = index
                while end < scalars.endIndex, isIdentifierPart(scalars[end]) {
                    end = scalars.index(after: end)
                }
                let word = String(scalars[index..<end])
                var next = end
                while next < scalars.endIndex, scalars[next].properties.isWhitespace {
                    next = scalars.index(after: next)
                }
                if keyPosition, next < scalars.endIndex, scalars[next] == ":" {
                    json.append(contentsOf: "\"\(word)\"".unicodeScalars)
                } else {
                    guard ["true", "false", "null"].contains(word) else { return nil }
                    json.append(contentsOf: word.unicodeScalars)
                }
                keyPosition = false
                index = end
                continue
            } else if ("0"..."9").contains(scalar) || punctuation.contains(scalar) {
                json.append(scalar)
                keyPosition = scalar == "{" || scalar == ","
                if scalar == "{" || scalar == "[" {
                    depth += 1
                } else if scalar == "}" || scalar == "]" {
                    depth -= 1
                    if depth == 0 {
                        let end = scalars.index(after: index)
                        let quoted = String(json)
                        guard let parsed = parse(in: quoted, from: quoted.startIndex),
                              parsed.end == quoted.endIndex
                        else { return nil }
                        return (parsed.object, end)
                    }
                }
            } else {
                return nil
            }
            index = scalars.index(after: index)
        }
        return nil
    }
}
