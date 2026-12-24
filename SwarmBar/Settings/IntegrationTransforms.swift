import Foundation

/// Pure text transforms behind the settings toggles: each takes a config
/// file's contents and returns the new contents, so the merge/removal
/// logic is testable without touching the filesystem. All of them are
/// idempotent (install replaces any prior SwarmBar entries) and
/// conservative (uninstall touches only entries that mention swarmbar).
enum IntegrationTransformError: Error, LocalizedError {
    case unparseable(String)

    var errorDescription: String? {
        switch self {
        case .unparseable(let detail): detail
        }
    }
}

/// Wraps a path in single quotes so a shell runs it as one word even when it
/// contains spaces. Embedded single quotes are closed, escaped, and reopened,
/// which is the only sequence a POSIX shell accepts inside single quotes.
///
/// Scalar by scalar, never by Character: a quote fused with a combining
/// mark (or after a prepending scalar) is one Character that is not "'",
/// so a Character search leaves it unescaped, while the shell reads its
/// 0x27 byte and ends the word there.
func shellQuoted(_ path: String) -> String {
    var quoted = String.UnicodeScalarView()
    quoted.append("'")
    for scalar in path.unicodeScalars {
        if scalar == "'" {
            quoted.append(contentsOf: "'\\''".unicodeScalars)
        } else {
            quoted.append(scalar)
        }
    }
    quoted.append("'")
    return String(quoted)
}

/// Which set of SwarmBar bridge entries a transform manages. One Mac can be
/// both a local machine and a remote host (a Mac in the fleet is), so the two
/// families can land in the very same config file. Each must install, replace
/// and remove only its own entries, or toggling a remote host off would
/// silently strip the local bridge, and the reverse. Every remote command,
/// script and plugin name contains `swarmbar-remote`; local ones contain
/// `swarmbar` and never that. This predicate is the only place that rule
/// lives.
enum BridgeFamily: Sendable {
    case local, remote

    func owns(_ command: String) -> Bool {
        switch self {
        case .remote: command.contains("swarmbar-remote")
        case .local: command.contains("swarmbar") && !command.contains("swarmbar-remote")
        }
    }
}

/// ~/.claude/settings.json: hook entries under hooks.<Event> arrays.
enum ClaudeHookTransform {
    static let events: [(name: String, timeout: Int)] = [
        ("PermissionRequest", 360),
        ("Stop", 5),
        ("UserPromptSubmit", 5),
        ("SessionEnd", 2),
    ]

    /// Reads the parsed commands rather than the raw text, because a file
    /// holding both families would satisfy a substring test for either.
    static func isInstalled(_ text: String, family: BridgeFamily = .local) -> Bool {
        guard let data = text.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            // Unparseable text: fall back to the script names themselves.
            switch family {
            case .local: return text.contains("swarmbar-hook.sh") && !text.contains("swarmbar-remote")
            case .remote: return text.contains("swarmbar-remote-hook.sh")
            }
        }
        // Valid JSON with no hooks object cannot hold a bridge, whatever else
        // mentions swarmbar (a permission rule, an env var).
        guard let hooks = root["hooks"] as? [String: Any] else { return false }
        return hooks.values.contains { value in
            (value as? [[String: Any]] ?? []).contains { mentionsSwarmBar($0, family: family) }
        }
    }

    static func install(_ text: String, scriptPath: String, family: BridgeFamily = .local) throws -> String {
        var root = try parse(text)
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, timeout) in events {
            var entries = (hooks[event] as? [[String: Any]] ?? []).filter { !mentionsSwarmBar($0, family: family) }
            entries.append([
                "hooks": [[
                    "type": "command",
                    "command": "bash \(shellQuoted(scriptPath)) \(event)",
                    "timeout": timeout,
                ]],
            ])
            hooks[event] = entries
        }
        root["hooks"] = hooks
        return try serialize(root)
    }

    static func uninstall(_ text: String, family: BridgeFamily = .local) throws -> String {
        var root = try parse(text)
        guard var hooks = root["hooks"] as? [String: Any] else { return text }
        var removed = false
        for (event, value) in hooks {
            guard let entries = value as? [[String: Any]] else { continue }
            let kept = entries.filter { !mentionsSwarmBar($0, family: family) }
            removed = removed || kept.count != entries.count
            hooks[event] = kept.isEmpty ? nil : kept
        }
        // Emptied by this removal, it goes too: a config that had no hooks
        // before SwarmBar must not keep an empty one after.
        root["hooks"] = removed && hooks.isEmpty ? nil : hooks
        return try serialize(root)
    }

    private static func mentionsSwarmBar(_ entry: [String: Any], family: BridgeFamily) -> Bool {
        guard let inner = entry["hooks"] as? [[String: Any]] else { return false }
        return inner.contains { ($0["command"] as? String).map(family.owns) == true }
    }

    private static func parse(_ text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw IntegrationTransformError.unparseable("settings.json is not valid JSON")
        }
        return root
    }

    private static func serialize(_ root: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

/// Kimi-family config.toml: [[hooks]] tables, appended inside marker
/// comments so removal is exact. Uninstall also sweeps unmarked [[hooks]]
/// tables that mention swarmbar (migration from hand-installed entries).
enum TomlHooksTransform {
    static let beginMarker = "# >>> SwarmBar hooks >>>"
    static let endMarker = "# <<< SwarmBar hooks <<<"
    static let remoteBeginMarker = "# >>> SwarmBar remote hooks >>>"
    static let remoteEndMarker = "# <<< SwarmBar remote hooks <<<"

    private static func markers(_ family: BridgeFamily) -> (begin: String, end: String) {
        switch family {
        case .local: (beginMarker, endMarker)
        case .remote: (remoteBeginMarker, remoteEndMarker)
        }
    }

    /// Deliberately NOT TurnStarted, which 0.32.0 added and which would be
    /// the more direct signal. It exists only in the newer engine's enum,
    /// and because `hooks` is not an entry-keyed config section, a build
    /// that does not recognise one event name drops the WHOLE block, taking
    /// approvals with it. The legacy engine is still selectable at runtime
    /// via KIMI_CODE_LEGACY_FLAG, which cannot be read when writing config.
    ///
    /// UserPromptSubmit is in both engines' enums, so it is safe on any
    /// build, and it is also the better signal for a status bar: it marks
    /// a turn the USER started, not the agent continuing itself after a
    /// stop hook, a retry, or a compaction.
    static let events: [(name: String, timeout: Int?)] = [
        ("PermissionRequest", nil),
        ("PermissionResult", nil),
        ("PreToolUse", 10),
        ("UserPromptSubmit", 5),
        ("Stop", 10),
        ("SessionEnd", nil),
    ]

    static func isInstalled(_ text: String, family: BridgeFamily = .local) -> Bool {
        let (begin, _) = markers(family)
        var inBlock = false
        var block: [String] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == begin { return true }
            if trimmed == "[[hooks]]" || trimmed.hasPrefix("[") || isMarker(trimmed) {
                if inBlock, block.contains(where: family.owns) { return true }
                inBlock = trimmed == "[[hooks]]"
                block = inBlock ? [line] : []
            } else if inBlock {
                block.append(line)
            }
        }
        return inBlock && block.contains(where: family.owns)
    }

    private static func isMarker(_ trimmed: String) -> Bool {
        [beginMarker, endMarker, remoteBeginMarker, remoteEndMarker].contains(trimmed)
    }

    /// `events` defaults to the full list; a remote host passes only the
    /// events its build accepts, since one unrecognised name makes a Kimi
    /// build drop the whole hooks section. Exactly the given events are
    /// written, in the given order.
    static func install(
        _ text: String, scriptPath: String, family: BridgeFamily = .local,
        events: [(name: String, timeout: Int?)] = TomlHooksTransform.events
    ) -> String {
        let (begin, end) = markers(family)
        if events.isEmpty { return uninstall(text, family: family) }
        var block = [begin]
        for (event, timeout) in events {
            block.append("")
            block.append("[[hooks]]")
            block.append("event = \"\(event)\"")
            block.append("command = \"\(shellQuoted(scriptPath)) \(event)\"")
            if let timeout { block.append("timeout = \(timeout)") }
        }
        block.append(end)
        let cleaned = uninstall(text, family: family).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned + "\n\n" + block.joined(separator: "\n") + "\n"
    }

    static func uninstall(_ text: String, family: BridgeFamily = .local) -> String {
        let (begin, end) = markers(family)
        var lines: [String] = []
        var inMarkedBlock = false
        var hadBlock = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == begin { inMarkedBlock = true; hadBlock = true; continue }
            if trimmed == end { inMarkedBlock = false; continue }
            // An unclosed block ends where the other family's block begins.
            if inMarkedBlock, isMarker(trimmed) { inMarkedBlock = false }
            if !inMarkedBlock { lines.append(line) }
        }
        // Sweep unmarked [[hooks]] tables that mention swarmbar.
        var kept: [String] = []
        var block: [String] = []
        var inHooksBlock = false
        func flush() {
            if inHooksBlock, block.contains(where: family.owns) {
                // dropped
            } else {
                kept.append(contentsOf: block)
            }
            block = []
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "[[hooks]]" {
                flush()
                inHooksBlock = true
                block = [line]
            } else if inHooksBlock, trimmed.hasPrefix("[") || isMarker(trimmed) {
                flush()
                inHooksBlock = false
                kept.append(line)
            } else if inHooksBlock {
                block.append(line)
            } else {
                kept.append(line)
            }
        }
        flush()
        let out = kept.joined(separator: "\n")
        // install set the block off with a blank line after the text's own
        // end; without this the removal left that line behind.
        guard hadBlock else { return out }
        let body = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? "" : body + "\n"
    }
}

/// OpenCode's opencode.json(c): a "plugin" array of module specs. The
/// plugin file itself lives in ~/.config/opencode/plugins/.
///
/// Only the "plugin" list is written, as an edit to the text around it:
/// every other byte stays the person's own. OpenCode follows the last
/// permission rule that matches, so the order a config is written in is
/// part of its policy, and writing the whole file back with sorted keys
/// once put a deny in front of the allow it was there to override.
///
/// A file this cannot edit is refused: one with comments, one that names
/// "plugin" twice, and one whose list is not plain names. SwarmBar cannot
/// keep what it does not understand, and reading such a list as empty
/// replaced or wiped the user's own plugins.
enum OpenCodeConfigTransform {
    static func isInstalled(_ text: String, family: BridgeFamily = .local) -> Bool {
        guard let data = text.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return text.components(separatedBy: "\n").contains { family.owns($0) }
        }
        return ((root["plugin"] as? [Any]) ?? []).contains { ($0 as? String).map(family.owns) ?? false }
    }

    /// Adds the entry at the end of the list, or puts it where an older one
    /// of this family stands, and drops any other of the family's.
    static func install(_ text: String, pluginSpec: String, family: BridgeFamily = .local) throws -> String {
        let config = try parse(text)
        let entry = JSONText.literal(pluginSpec)
        guard let plugin = try pluginMember(config) else { return adding(entry, to: config) }
        guard let names = try plainNames(plugin.value, in: config) else {
            return config.replacing([.init(plugin.value.range, Array("[".utf8) + entry + Array("]".utf8))])
        }
        let ours = names.indices.filter { family.owns(names[$0].name) }
        if let first = ours.first {
            var edits = removing(Set(ours.dropFirst()), from: names.map(\.range), in: config)
            if !names[first].name.utf8.elementsEqual(pluginSpec.utf8) {
                edits.append(.init(names[first].range, entry))
            }
            return edits.isEmpty ? text : config.replacing(edits)
        }
        guard let last = names.last else {
            // A list that is there but empty gets a space no list SwarmBar
            // adds has, which is how uninstall knows to leave the list.
            let inside = plugin.value.range.lowerBound + 1
            return config.replacing([.init(inside..<inside, Array(" ".utf8) + entry)])
        }
        let gap = config.bytes[config.whitespace(before: last.range.lowerBound)]
        let spaced = names.count > 1 || gap.contains(newline) ? Array(gap) : Array(" ".utf8)
        let end = last.range.upperBound
        return config.replacing([.init(end..<end, Array(",".utf8) + spaced + entry)])
    }

    /// Takes the family's entries back out, and the list with them when
    /// installing is what added it, which leaves the bytes that were there
    /// before.
    static func uninstall(_ text: String, family: BridgeFamily = .local) throws -> String {
        let config = try parse(text)
        guard let plugin = try pluginMember(config), let names = try plainNames(plugin.value, in: config)
        else { return text }
        let ours = Set(names.indices.filter { family.owns(names[$0].name) })
        guard let first = names.first, !ours.isEmpty else { return text }
        if ours.count < names.count {
            return config.replacing(removing(ours, from: names.map(\.range), in: config))
        }
        let opening = config.whitespace(before: first.range.lowerBound)
        if config.bytes[opening].elementsEqual(" ".utf8) {
            let closing = config.whitespace(before: plugin.value.range.upperBound - 1)
            return config.replacing([.init(opening.lowerBound..<closing.lowerBound)])
        }
        if let index = config.members.firstIndex(where: { $0.key == pluginKey }), config.members.count > 1 {
            return config.replacing(removing([index], from: config.members.map(\.range), in: config))
        }
        // The list was all there was. One written over several lines went
        // into an object with nothing in it, not even a space (`adding`).
        let end = config.root.range.upperBound - 1
        let kept = config.bytes[opening].contains(newline) ? end : config.whitespace(before: end).lowerBound
        return config.replacing([.init((config.root.range.lowerBound + 1)..<kept)])
    }

    /// `text` with its permission rules in the order `original` has them,
    /// or nil when they are already. For a config an earlier version wrote
    /// back with sorted keys, whose backup still has the order its owner
    /// wrote. Rules move and never change: one added since keeps its place,
    /// one that says something else now still says it, and one taken out
    /// stays out.
    static func restoringRuleOrder(_ text: String, from original: String) -> String? {
        guard let config = JSONText(text), let before = JSONText(original) else { return nil }
        let originals = ruleSections(before)
        let edits = ruleSections(config).compactMap { path, rules -> JSONText.Edit? in
            guard let wanted = originals[path] else { return nil }
            let ordered = config.text(of: rules, inOrderOf: wanted)
            return config.bytes[rules.range].elementsEqual(ordered) ? nil : .init(rules.range, ordered)
        }
        return edits.isEmpty ? nil : config.replacing(edits)
    }

    /// Whether `text` is, to the byte, what an earlier version's install
    /// made of `original`: read into a dictionary, the entry added, and
    /// written back with sorted keys. If so nobody has touched the file
    /// since, and undoing that install is giving `original` back. The same
    /// if all that has happened since is SwarmBar putting the rules back in
    /// their order.
    ///
    /// Byte for byte, because two configs that say the same in another
    /// order are not the same config to OpenCode. Never for an `original`
    /// with an entry of the family's in it: the plugin file goes when the
    /// entry does, and OpenCode does not start with an entry whose file is
    /// gone.
    static func isOlderInstall(_ text: String, of original: String, family: BridgeFamily) -> Bool {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let others = try? names(original), !others.contains(where: family.owns),
              let entry = (try? names(text))?.last(where: family.owns),
              var root = (try? JSONSerialization.jsonObject(
                with: Data((trimmed.isEmpty ? "{}" : trimmed).utf8))) as? [String: Any]
        else { return false }
        root["plugin"] = others + [entry]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return false }
        let written = String(decoding: data, as: UTF8.self) + "\n"
        return written.utf8.elementsEqual(text.utf8)
            || restoringRuleOrder(written, from: original)?.utf8.elementsEqual(text.utf8) == true
    }

    /// Where OpenCode reads permission rules from, by the keys that lead
    /// there: "permission", and "tools", the older form it turns into the
    /// same rules in the same order, for the whole config and in each agent
    /// or mode. Of a key written twice the last counts, as it does there.
    private static func ruleSections(_ config: JSONText) -> [[[UInt8]]: JSONText.Node] {
        var sections: [[[UInt8]]: JSONText.Node] = [:]
        func add(_ members: [JSONText.Member], within path: [[UInt8]]) {
            for member in members where ruleKeys.contains(member.key) {
                sections[path + [member.key]] = member.value
            }
        }
        add(config.members, within: [])
        for holder in config.members where ruleHolders.contains(holder.key) {
            guard case .object(let agents) = holder.value.kind else { continue }
            for agent in agents {
                guard case .object(let members) = agent.value.kind else { continue }
                add(members, within: [holder.key, agent.key])
            }
        }
        return sections
    }

    private static let ruleKeys = ["permission", "tools"].map { Array($0.utf8) }
    private static let ruleHolders = ["agent", "mode"].map { Array($0.utf8) }
    private static let pluginKey = Array("plugin".utf8)
    private static let newline = UInt8(ascii: "\n")

    /// The config with a "plugin" list of just `entry` after everything
    /// else in it, written the way the rest of the file is: the same
    /// indentation and line endings, or all on one line.
    private static func adding(_ entry: [UInt8], to config: JSONText) -> String {
        guard let last = config.members.last else {
            let inside = (config.root.range.lowerBound + 1)..<(config.root.range.upperBound - 1)
            let space = Array(config.bytes[inside])
            let line = config.bytes.contains(UInt8(ascii: "\r")) ? "\r\n" : "\n"
            if space.isEmpty {
                return config.replacing([.init(inside, list(entry, colon: ": ", line: line, indent: "  ")
                    + Array(line.utf8))])
            }
            let lead = space.contains(newline) ? Array("\(line)  ".utf8) : space
            return config.replacing([
                .init(inside.lowerBound..<inside.lowerBound, lead + list(entry, colon: ": "))])
        }
        let gap = config.bytes[config.whitespace(before: last.range.lowerBound)]
        let between = String(decoding: config.bytes[last.keyRange.upperBound..<last.value.range.lowerBound], as: UTF8.self)
        let colon = between.utf8.contains(newline) ? ": " : between
        let member: [UInt8]
        if let lineEnd = gap.lastIndex(of: newline) {
            let isCRLF = gap[..<lineEnd].last == UInt8(ascii: "\r")
            member = list(entry, colon: colon, line: isCRLF ? "\r\n" : "\n",
                          indent: String(decoding: gap[(lineEnd + 1)...], as: UTF8.self))
        } else {
            let space = config.members.count > 1 ? Array(gap) : Array((colon == ":" ? "" : " ").utf8)
            member = space + list(entry, colon: colon)
        }
        let end = last.range.upperBound
        return config.replacing([.init(end..<end, Array(",".utf8) + member)])
    }

    /// `"plugin": [entry]`, over several lines when it is given a line
    /// ending and the indentation of the file's members.
    private static func list(
        _ entry: [UInt8], colon: String, line: String? = nil, indent: String = ""
    ) -> [UInt8] {
        let start = line.map { $0 + indent } ?? ""
        return Array("\(start)\"plugin\"\(colon)[\(start)\(line == nil ? "" : indent)".utf8)
            + entry + Array("\(start)]".utf8)
    }

    /// The edits that take some of a list's items out, each with the comma
    /// that set it off, and leave at least one.
    private static func removing(
        _ dropped: Set<Int>, from items: [Range<Int>], in config: JSONText
    ) -> [JSONText.Edit] {
        guard let first = items.indices.first(where: { !dropped.contains($0) }) else { return [] }
        var edits: [JSONText.Edit] = []
        if first > 0 { edits.append(.init(items[0].lowerBound..<items[first].lowerBound)) }
        for index in items.indices where index > first && dropped.contains(index) {
            let comma = config.whitespace(before: items[index].lowerBound).lowerBound - 1
            edits.append(.init(comma..<items[index].upperBound))
        }
        return edits
    }

    /// The one "plugin" member, or nil when there is none. Two are refused:
    /// OpenCode takes the last and other readers the first.
    private static func pluginMember(_ config: JSONText) throws -> JSONText.Member? {
        let found = config.members.filter { $0.key == pluginKey }
        guard found.count < 2 else {
            throw IntegrationTransformError.unparseable(
                "opencode config has two \"plugin\" lists; edit it by hand")
        }
        return found.first
    }

    /// The names in the "plugin" list, none where there is no list.
    private static func names(_ text: String) throws -> [String] {
        let config = try parse(text)
        guard let plugin = try pluginMember(config) else { return [] }
        return try plainNames(plugin.value, in: config)?.map(\.name) ?? []
    }

    /// The "plugin" list, which must be plain names, each with its place.
    /// Nil for null, which is no list; anything else is a hand edit.
    private static func plainNames(
        _ value: JSONText.Node, in config: JSONText
    ) throws -> [(name: String, range: Range<Int>)]? {
        if case .other = value.kind, config.bytes[value.range].elementsEqual("null".utf8) { return nil }
        guard case .array(let items) = value.kind else { throw notPlainNames }
        return try items.map { item in
            guard let name = config.string(item) else { throw notPlainNames }
            return (name, item.range)
        }
    }

    private static let notPlainNames = IntegrationTransformError.unparseable(
        "opencode config's \"plugin\" list holds something other than plain names; edit it by hand")

    /// An empty file is an empty config, as OpenCode reads it.
    private static func parse(_ text: String) throws -> JSONText {
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let config = JSONText(isBlank ? "{}\n" : text) else {
            throw IntegrationTransformError.unparseable(
                "opencode config could not be parsed (comments in .jsonc are not supported); edit it by hand")
        }
        return config
    }
}
