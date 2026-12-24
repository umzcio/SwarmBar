import Foundation

/// Whose order the permission rules in an OpenCode config are in, going by
/// the backup taken before SwarmBar first changed the file.
///
/// OpenCode follows the last rule that matches. Versions of SwarmBar that
/// wrote the whole config back did it with sorted keys, which could put a
/// deny in front of the allow it was there to override. The backup still
/// has the order its owner wrote.
enum OpenCodeRuleOrder: Equatable {
    /// Their owner's: the backup's, or one they have given them since.
    case owners
    /// Still the one a sort left. `restored` is the config with its rules
    /// in the backup's order, or nil where only a person can put them back.
    case sorted(restored: String?)
    /// Not known: one of the two files can't be read.
    case unknown

    /// Either text is nil for a file that is there and can't be read.
    static func of(_ text: String?, backup: String?) -> Self {
        of(text.map(OpenCodeConfig.init), backup: backup.map(OpenCodeConfig.init))
    }

    static func of(_ file: OpenCodeConfig?, backup: OpenCodeConfig?) -> Self {
        let (config, before) = (file?.asRead, backup?.asRead)
        let (rules, originals) = (config.map(sections), before.map(sections))
        guard let file, let config, let before, let rules, let originals else {
            // The one that can be read may settle it: with no rules now, or
            // none then that a sort would have moved, no order was lost.
            let isSettled = rules?.isEmpty == true || originals?.values.contains(where: isMovedByASort) == false
            return isSettled ? .owners : .unknown
        }
        var edits: [JSONText.Edit] = []
        // SwarmBar edits no file with comments.
        var byHand = file.json == nil
        // Whose "permission" has a rule written since, and whose "tools" moves.
        var changed: Set<[[UInt8]]> = [], moved: Set<[[UInt8]]> = []
        for (path, section) in rules {
            var restoration = Restoration(config: config, before: before)
            let isKnown = restoration.write(section, originals[path])
            if path.last == permissionKey, !isKnown { changed.insert(Array(path.dropLast())) }
            guard restoration.foundSorted else { continue }
            if path.last == toolsKey { moved.insert(Array(path.dropLast())) }
            edits.append(.init(section.range, restoration.text))
            byHand = byHand || restoration.byHand
        }
        guard !edits.isEmpty, !wasNeverSorted(config.root, since: before.root) else { return .owners }
        // OpenCode 1 gives a tool that is in both the place it has in "tools"
        // with the rules it has in "permission", so moving the one moves the
        // other as well.
        byHand = byHand || !changed.isDisjoint(with: moved)
        return .sorted(restored: byHand ? nil : config.replacing(edits))
    }

    /// What to tell the person about the config at `path`, or nil when
    /// there is nothing to say. SwarmBar can put the rules back only where
    /// `restored` says how.
    func notice(_ path: String) -> String? {
        switch self {
        case .owners: nil
        case .sorted(restored: _?): Self.sortedNotice(path)
        case .sorted(restored: nil):
            Self.sortedNotice(path) + " Put them back by hand, keeping what has changed since: "
                + "\(path).backup-swarmbar has the order from before."
        case .unknown:
            "SwarmBar can't check whether an earlier version sorted the permission rules in \(path). OpenCode "
                + "follows the last one that matches, so compare them with \(path).backup-swarmbar."
        }
    }

    /// "May have", since sorted is also an order they could have chosen.
    static func sortedNotice(_ place: String) -> String {
        "An earlier version of SwarmBar may have sorted the permission rules in \(place), "
            + "and OpenCode follows the last one that matches."
    }

    /// Where OpenCode reads permission rules from, by the keys that lead
    /// there: "permission", and "tools", the older form it turns into the
    /// same rules in the same order, for the whole config and in each agent
    /// or mode. Of a key written twice the last counts, as it does there.
    private static func sections(_ config: JSONText) -> [[[UInt8]]: JSONText.Node] {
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

    private static let permissionKey = Array("permission".utf8)
    private static let toolsKey = Array("tools".utf8)
    private static let ruleKeys = [permissionKey, toolsKey]
    private static let ruleHolders = ["agent", "mode"].map { Array($0.utf8) }

    /// Writes a section of rules out again, each object that is still as a
    /// sort left it with its members in the backup's order. Only what the
    /// two files share moves, and only among the places it holds already:
    /// nothing is added, taken out or changed. An object in any other order
    /// has been arranged by a person since, and stays as it is.
    private struct Restoration {
        let config: JSONText
        let before: JSONText
        private(set) var text: [UInt8] = []
        private(set) var foundSorted = false
        /// Whether the text is not one to write, because a rule added or
        /// changed since would end up on the other side of another. Whoever
        /// wrote it put it after the ones it is to override, so an allow
        /// moved behind a newer deny would allow what that deny was added
        /// to stop.
        private(set) var byHand = false

        /// Returns whether the backup has every one of the rules as it is.
        @discardableResult
        mutating func write(_ rules: JSONText.Node, _ original: JSONText.Node?) -> Bool {
            guard case .object(let mine) = rules.kind, case .object(let theirs)? = original?.kind else {
                text += config.bytes[rules.range]
                return original.map { config.isSame(rules, as: $0, in: before) } ?? false
            }
            let originals = Dictionary(theirs.map { ($0.key, $0.value) }, uniquingKeysWith: { $1 })
            // The member that goes in each place.
            var order = Array(mine.indices)
            let (now, then) = sharedKeys(mine, theirs)
            if now != then, isSorted(now) {
                foundSorted = true
                let indexes = Dictionary(zip(mine.map(\.key), mine.indices), uniquingKeysWith: { first, _ in first })
                // A key written twice has no one place to go to.
                if indexes.count < mine.count { byHand = true }
                let shared = mine.indices.filter { originals[mine[$0].key] != nil }
                for (place, key) in zip(shared, then) { order[place] = indexes[key]! }
            }
            var allKnown = true
            var furthest = -1
            var next = rules.range.lowerBound
            for (place, index) in order.enumerated() {
                let member = mine[index]
                text += config.bytes[next..<mine[place].range.lowerBound]
                text += config.bytes[member.range.lowerBound..<member.value.range.lowerBound]
                next = mine[place].range.upperBound
                if !write(member.value, originals[member.key]) {
                    allKnown = false
                    // In its own place still, with the same ones before it?
                    if index != place || furthest > place { byHand = true }
                }
                furthest = max(furthest, index)
            }
            text += config.bytes[next..<rules.range.upperBound]
            return allKnown
        }
    }

    /// Whether a sort would change the order of anything in here.
    private static func isMovedByASort(_ node: JSONText.Node) -> Bool {
        guard case .object(let members) = node.kind else { return false }
        return !isSorted(members.map(\.key)) || members.contains { isMovedByASort($0.value) }
    }

    /// Whether anything but the rules is still in an order its owner gave
    /// it. The sort took in the whole file, so then none has been near this
    /// one since the backup, and a person moved whatever has moved. Without
    /// this, somebody who put their catch-all first, where OpenCode wants
    /// it and a sort would too, was told to take that back.
    private static func wasNeverSorted(_ node: JSONText.Node, since original: JSONText.Node) -> Bool {
        guard case .object(let mine) = node.kind, case .object(let theirs) = original.kind else { return false }
        let (now, then) = sharedKeys(mine, theirs)
        if now == then, !isSorted(now) { return true }
        let originals = Dictionary(theirs.map { ($0.key, $0.value) }, uniquingKeysWith: { $1 })
        return mine.contains { member in
            guard !ruleKeys.contains(member.key), let original = originals[member.key] else { return false }
            return wasNeverSorted(member.value, since: original)
        }
    }

    /// The keys two objects share, each once, in the order either has them.
    private static func sharedKeys(
        _ mine: [JSONText.Member], _ theirs: [JSONText.Member]
    ) -> (mine: [[UInt8]], theirs: [[UInt8]]) {
        func keys(_ members: [JSONText.Member], in others: [JSONText.Member]) -> [[UInt8]] {
            var wanted = Set(others.map(\.key))
            return members.map(\.key).filter { wanted.remove($0) != nil }
        }
        return (keys(mine, in: theirs), keys(theirs, in: mine))
    }

    /// Whether keys are in the order that sort gives them. It goes by more
    /// than their letters, so JSONSerialization, which did it, is asked.
    ///
    /// Of a few at a time, each lot from the last key of the one before. An
    /// NSDictionary is what tells apart two keys that Swift calls equal, and
    /// a host can choose keys that all land in one place in it, where each
    /// is compared with every other.
    private static func isSorted(_ keys: [[UInt8]]) -> Bool {
        stride(from: 0, to: keys.count - 1, by: keysAtOnce - 1).allSatisfy { start in
            let some = keys[start..<min(start + keysAtOnce, keys.count)]
            let object = NSDictionary(
                objects: some.map { _ in 0 }, forKeys: some.map { String(decoding: $0, as: UTF8.self) as NSString })
            guard let data = try? JSONSerialization.data(
                    withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
                  let sorted = JSONText(String(decoding: data, as: UTF8.self))
            else { return false }
            return sorted.members.lazy.map(\.key).elementsEqual(some)
        }
    }

    private static let keysAtOnce = 64
}
