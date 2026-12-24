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
        var index = start
        while index < scalars.endIndex, scalars[index].properties.isWhitespace {
            index = scalars.index(after: index)
        }
        guard index < scalars.endIndex, scalars[index] == "{" else { return nil }
        let open = index
        var inString = false
        var escaped = false
        var stringStart = index
        var stringHasEscape = false
        // The names met so far in each object and list still open, outermost
        // first. Compared as Strings, which match by canonical equivalence:
        // a superset of scalar equality, so two keys that differ only in
        // normalization are refused too rather than left to the bridge
        // into a Swift dictionary to pick between.
        var names: [Set<String>] = []
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if inString {
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                    stringHasEscape = true
                } else if scalar == "\"" {
                    inString = false
                    if checkingKeys {
                        // A string followed by a colon is a key.
                        var next = scalars.index(after: index)
                        while next < scalars.endIndex, scalars[next].properties.isWhitespace {
                            next = scalars.index(after: next)
                        }
                        if next < scalars.endIndex, scalars[next] == ":" {
                            let written = String(scalars[scalars.index(after: stringStart)..<index])
                            guard !stringHasEscape || names.count > 1,
                                  let key = stringHasEscape ? unescaped(written) : written,
                                  key != "__proto__",
                                  names[names.count - 1].insert(ignoringCase ? caseFolded(key) : key).inserted
                            else { return nil }
                        }
                    }
                }
            } else if scalar == "\"" {
                inString = true
                stringStart = index
                stringHasEscape = false
            } else if scalar == "{" || scalar == "[" {
                guard names.count < maxDepth else { return nil }
                names.append([])
            } else if scalar == "}" || scalar == "]" {
                names.removeLast()
                if names.isEmpty {
                    let end = scalars.index(after: index)
                    let data = Data(String(scalars[open..<end]).utf8)
                    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    else { return nil }
                    return (object, end)
                }
            }
            index = scalars.index(after: index)
        }
        return nil
    }

    /// What a key written with escapes reads as, or nil when JSON allows no
    /// such string.
    private nonisolated static func unescaped(_ written: String) -> String? {
        let list = try? JSONSerialization.jsonObject(with: Data("[\"\(written)\"]".utf8))
        return (list as? [String])?.first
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

    /// A tool call's arguments out of something JSONSerialization parsed,
    /// for an approval row to show, or nil when they cannot be shown whole:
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
        // A loop, for the same small stacks: the parser takes 512 levels.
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
