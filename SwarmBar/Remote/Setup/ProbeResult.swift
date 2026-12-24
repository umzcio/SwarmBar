import Foundation

/// What `python3 - probe` reported about a host: the helper run once, from
/// stdin, before anything is installed there. Read-only on the host, and the
/// only input the setup wizard's assessment and plan have.
struct ProbeResult: Decodable, Sendable, Equatable {
    /// An agent config file the setup plan may edit, read as it stood when
    /// the probe ran. `text` is nil when the file was too big or not UTF-8,
    /// and the plan cannot edit what it did not read. Both are nil when the
    /// file is there but could not be read at all, which is never the same
    /// as the file being absent.
    struct ConfigFile: Decodable, Sendable, Equatable {
        var tool: String
        /// Resolved through symlinks, so profiles sharing one file name it once.
        var path: String
        var sha256: String?
        var text: String?
        /// The file's identity. Profiles sharing one file by hardlink name
        /// it under two realpaths, and the plan must write it once: a second
        /// write would find the hash it expected already gone. Unsigned,
        /// since an inode number can use all 64 bits.
        var dev: UInt64? = nil
        var ino: UInt64? = nil
        /// The .backup-swarmbar beside it, which Undo writes back when it
        /// means what removing SwarmBar's entries made.
        var backupText: String? = nil
        /// True when there is one and it could not be read, which is not
        /// the same as there being none. A helper that predates this says
        /// nothing either way.
        var backupUnreadable: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case tool, path, sha256, text, dev, ino
            case backupText = "backup_text"
            case backupUnreadable = "backup_unreadable"
        }

        /// The file without its text or its backup's, or with both, as the
        /// helper reports one it did not read: a backup that is there still
        /// says so.
        fileprivate func keeping(text isKept: Bool, backup isBackupKept: Bool) -> ConfigFile {
            var file = self
            if !isKept { file.text = nil }
            if !isBackupKept, backupText != nil {
                file.backupText = nil
                file.backupUnreadable = true
            }
            return file
        }
    }

    /// One of SwarmBar's remote bridge files in a home. `sha256` is nil
    /// when the file is absent, and also when `unreadable` says it is there
    /// but could not be read, which must never plan as a new file.
    struct BridgeFile: Decodable, Sendable, Equatable {
        var path: String
        var sha256: String?
        /// Optional only so a probe that leaves it out still decodes.
        var unreadable: Bool? = nil
    }

    /// A Claude config dir in use (it has projects/), by realpath.
    /// `settings` is "present", "missing" or "unreadable". A profile with
    /// no settings.json still needs hooks, and only this says where.
    struct ClaudeDir: Decodable, Sendable, Equatable {
        var path: String
        var settings: String
    }

    /// An installed copy of SwarmBar's helper. `sha256` is nil when the file
    /// is there but this view cannot read it, which is the normal state of
    /// root's mode 700 copy seen without sudo.
    struct HelperFile: Decodable, Sendable, Equatable {
        var path: String
        var sha256: String?
    }

    /// What was reported of each home, by its path. That is looked up as the
    /// host has it (ExactName), since a plan goes to these for every home a
    /// host lists, a dozen times each.
    struct HomeTable<Entry: Decodable & Equatable & Sendable>: Decodable, Equatable, Sendable, ExpressibleByDictionaryLiteral {
        private struct Path: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        private var entries: [ExactName: Entry] = [:]

        init(dictionaryLiteral entries: (String, Entry)...) {
            for (path, entry) in entries { self[path] = entry }
        }

        init(from decoder: any Decoder) throws {
            let table = try decoder.container(keyedBy: Path.self)
            for path in table.allKeys { self[path.stringValue] = try table.decode(Entry.self, forKey: path) }
        }

        subscript(path: String) -> Entry? {
            get { entries[ExactName(path)] }
            set { entries[ExactName(path)] = newValue }
        }

        var count: Int { entries.count }
        var values: some Collection<Entry> { entries.values }
    }

    /// The ssh alias that was probed. Set by the runner, never by the host.
    var alias: String = ""
    var protocolVersion: Int
    var system: String
    var python: String
    var hostname: String
    /// The account the probe ran as: the login user, or root under sudo.
    var user: String
    var euid: Int
    var sudoOK: Bool
    var homes: [RemoteHome]
    var processes: [RemoteProcessRecord]
    /// True when ps failed, so an empty `processes` is unknown, not none.
    var processesFailed: Bool = false
    /// Keyed by home path: which tools have their state directory there.
    var tools: HomeTable<[String]>
    /// Keyed by home path: which tools' remote bridges are in place there.
    var installed: HomeTable<[String]>
    /// Keyed by home path: tools whose setup state could not be told,
    /// because a config that would say could not be read.
    var installedUnknown: HomeTable<[String]> = [:]
    var configs: HomeTable<[ConfigFile]> = [:]
    /// Keyed by home path. Optional, like `claudeDirs`, so a probe from an
    /// older installed helper still decodes and reads as needing setup.
    var bridges: HomeTable<[BridgeFile]>? = nil
    /// Keyed by home path.
    var claudeDirs: HomeTable<[ClaudeDir]>? = nil
    /// Keyed by home path: the home's realpath, which every reported file
    /// path is spelled under. Darwin's /var/root is /private/var/root. Nil
    /// from a helper that predates it.
    var realHomes: HomeTable<String>? = nil
    var helper: [HelperFile] = []
    /// The probing helper's own sha256 when it ran from an installed file,
    /// as it does under the narrow sudo rule; nil when it came from stdin.
    var selfSHA256: String?
    var warnings: [String] = []
    /// Whether a home was reported in a way that can't be used, and so is
    /// not in `homes`. Set where the reply is read, never by the host.
    var homesLeftOut = false

    enum CodingKeys: String, CodingKey {
        case system, python, hostname, user, euid, homes, processes, tools, installed, configs, helper,
             warnings, bridges
        case protocolVersion = "protocol"
        case sudoOK = "sudo_ok"
        case processesFailed = "processes_failed"
        case installedUnknown = "installed_unknown"
        case selfSHA256 = "self_sha256"
        case claudeDirs = "claude_dirs"
        case realHomes = "real_homes"
    }

    /// Whether a string could be one of the few words the helper has for a
    /// tool, a process or a profile's settings: short, and in ASCII. Only
    /// then is it compared with them. A host can send megabytes for one, or
    /// tens of thousands with an accent or two in them, and to find that
    /// they are not "claude" took up to minutes (String.hasLongRunOfMarks).
    private static func isWord(_ name: String) -> Bool {
        name.utf8.count <= 32 && name.utf8.allSatisfy { $0 < 0x80 }
    }

    /// The helper's tool names, as in its SPECS table and the probe's
    /// `tools`, `installed` and `configs`.
    static func tool(named name: String) -> AgentTool? {
        guard isWord(name) else { return nil }
        return switch name {
        case "claude": .claudeCode
        case "codex": .codex
        case "kimi": .kimiCode
        case "bearcode": .bearCode
        case "opencode": .openCode
        case "grok": .grokBuild
        case "antigravity": .antigravity
        default: nil
        }
    }

    /// A process's resolved name, the way discovery maps it: both Kimi
    /// binaries are Kimi Code, and Antigravity's CLI is `agy`.
    static func tool(forProcess comm: String) -> AgentTool? {
        guard isWord(comm) else { return nil }
        return switch comm {
        case "claude": .claudeCode
        case "codex": .codex
        case "kimi", "kimi-code": .kimiCode
        case "bearcode": .bearCode
        case "opencode": .openCode
        case "grok": .grokBuild
        case "agy": .antigravity
        default: nil
        }
    }

    /// The accounts that run these, each once, in order.
    static func accounts(running processes: [RemoteProcessRecord]) -> [String] {
        Set(processes.map { ExactName($0.user) }).sorted().map(\.text)
    }

    /// Fixed ceilings on what one probe reply may list, as
    /// RemoteSnapshot.Limits has for a snapshot. The host decides every
    /// record, and the planner makes changes from them on the main actor,
    /// so past these the reply is refused before anything is assessed or
    /// planned. Far above an honest host: the helper lists at most 32
    /// Claude profiles a home and bounds its warnings.
    struct Limits: Sendable {
        /// Every listed thing: homes, processes and their open files,
        /// warnings, helpers, and each home's tools, configs, bridges and
        /// Claude dirs.
        let records: Int
        /// Every config's text and backup text, summed. A plan goes through
        /// as much of a reply within this as weighs no more (`weight`).
        let textBytes: Int
        /// What the homes are called, summed: the path, realpath and owner
        /// of each. Reading a reply looks some of that up as Strings, where
        /// a name past ASCII can take a hundred times as long as another. So
        /// all such names among the reply's own, the tables' above all, are
        /// held to as much (ProbeRunner.hasUnusableName). As many homes as
        /// `records` leaves room for come to no more, each with a dozen
        /// letters of any script to its name.
        var nameBytes = 2 * 1024 * 1024

        static let standard = Limits(records: 50_000, textBytes: 24 * 1024 * 1024)
    }

    /// What is over `limits`, or nil when the reply is within them.
    func excess(_ limits: Limits = .standard) -> String? {
        func entries<T>(_ table: HomeTable<[T]>?) -> Int {
            table?.values.reduce(0) { $0 + 1 + $1.count } ?? 0
        }
        let records = homes.count + processes.count + processes.reduce(0) { $0 + $1.open.count }
            + warnings.count + helper.count + (realHomes?.count ?? 0)
            + entries(tools) + entries(installed) + entries(installedUnknown) + entries(configs)
            + entries(bridges) + entries(claudeDirs)
        guard records <= limits.records else { return "\(records) records is over the \(limits.records) limit" }
        let text = configs.values.joined().reduce(0) {
            $0 + ($1.text?.utf8.count ?? 0) + ($1.backupText?.utf8.count ?? 0)
        }
        guard text <= limits.textBytes else { return "\(text) bytes of config text is over the limit" }
        let names = homes.reduce(0) { $0 + $1.path.utf8.count + $1.user.utf8.count }
            + (realHomes?.values.reduce(0) { $0 + $1.utf8.count } ?? 0)
        guard names <= limits.nameBytes else { return "\(names) bytes of home names is over the limit" }
        return nil
    }

    /// Why a reply that decoded is still not used. In fixed words: what was
    /// wrong with it is the host's own text, and is not repeated.
    struct Unusable: Error, Equatable {
        var reason: String
    }

    /// The longest path a config, a profile or a bridge file is taken at:
    /// macOS's own limit, and far past where a real one sits on Linux.
    static let maxPathBytes = 1024

    /// The reply with every string in it fit to show and to use, or why it
    /// is not used at all. Done here and only here, where the reply is read:
    /// the host decides each of these strings, and one that reached a row as
    /// it came was megabytes for SwiftUI to lay out on the main thread each
    /// time Settings, Hosts was opened.
    ///
    /// What is only shown becomes one bounded, neutral line (DisplayText).
    /// What is also matched, written to or put in a command (names, paths,
    /// hashes) is never altered, since a cut path is another file: it is
    /// taken as it came or refused. A home's owner names the folders in it,
    /// so what is reported of one home can cost only that home.
    func usable(within limits: Limits = .standard) throws(Unusable) -> ProbeResult {
        if let excess = excess(limits) {
            throw Unusable(reason: "The host's reply was too large to use: \(excess)")
        }
        guard [system, hostname, user].allSatisfy(Self.isPlain) else {
            throw Unusable(reason: "The host's reply gave an account or host name that is too long or has hidden characters")
        }
        var result = self
        result.python = DisplayText.line(python)
        // Far more than the helper sends, and nobody reads that many.
        result.warnings = warnings.prefix(1_000).map { DisplayText.line($0) }
        result.processes = processes.map(\.forSetup)
        // One that can't be used counts as not reported, which never reads
        // as a helper that is current or in place.
        result.helper = helper.filter { Self.isPath($0.path) && Self.isHash($0.sha256) }
        if !Self.isHash(selfSHA256) { result.selfSHA256 = nil }
        // Once each first, so no home's entries are gone through twice.
        result.keepEachHomeOnce()
        let listed = result.homes.count
        result.homes = result.homes.filter(isUsable)
        if result.homes.count < listed { result.homesLeftOut = true }
        result.keepOwnBridges()
        result.keepTextsThatCanBeRead(limits.textBytes)
        return result
    }

    /// Leaves in each home the bridge files that SwarmBar has there, each
    /// once. Those three are all the helper lists, and all that is looked for
    /// in what it lists, for one tool after another in every home.
    private mutating func keepOwnBridges() {
        for home in homes {
            guard let listed = bridges?[home.path] else { continue }
            var own = Set(SetupPlanner.bridgePaths(home: home.path).map(ExactName.init))
            bridges?[home.path] = listed.filter { own.remove(ExactName($0.path)) != nil }
        }
    }

    /// Leaves out each config text and backup that no plan is to go through,
    /// as the helper leaves out one past its own limits: the config keeps
    /// its path and hash, and reads as one that could not be read.
    ///
    /// That is a text longer than the helper ever sends (CONFIG_TEXT_MAX),
    /// or one nothing can compare (String.hasLongRunOfMarks), and then
    /// whatever there is no room for in `most`. The homes with the least to
    /// read go first there, as they do at the helper, so one with too much
    /// is the one that goes without, and costs no other home anything. Of
    /// two with as much, the one listed first.
    private mutating func keepTextsThatCanBeRead(_ most: Int) {
        var weighed: [(home: String, weight: Int, files: [(file: ConfigFile, weight: Int)])] = []
        for home in homes {
            guard let files = configs[home.path] else { continue }
            let each = files.map { file in
                let text = file.text.flatMap(Self.weight), backup = file.backupText.flatMap(Self.weight)
                return (file: file.keeping(text: text != nil, backup: backup != nil), weight: (text ?? 0) + (backup ?? 0))
            }
            weighed.append((home.path, each.reduce(0) { $0 + $1.weight }, each))
        }
        var room = most
        for place in weighed.indices.sorted(by: { (weighed[$0].weight, $0) < (weighed[$1].weight, $1) }) {
            configs[weighed[place].home] = weighed[place].files.map { file, weight in
                guard weight <= room else { return file.keeping(text: false, backup: false) }
                room -= weight
                return file
            }
        }
    }

    /// What it takes to go through a text, in bytes of a plain one, or nil
    /// for one that nothing goes through.
    ///
    /// Its length alone says little. Every key is put in a table, compared
    /// and sorted, every value, escape and line is taken on its own, and
    /// past ASCII each comparison takes several times as long. So 24 MB of
    /// short keys held up the main actor for seconds, and 24 MB of real
    /// configs for a tenth of one.
    private static func weight(_ text: String) -> Int? {
        guard text.utf8.count <= JSONText.maxBytes, !text.hasLongRunOfMarks else { return nil }
        var weight = 0
        // A key is a string before a colon, and goes back to what set it off.
        var last: UInt8 = 0, sinceSetOff = 0
        for byte in text.utf8 {
            sinceSetOff += 1
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"):
                weight += 1
                continue
            case UInt8(ascii: "\n"):
                weight += 8
                continue
            case UInt8(ascii: ","), UInt8(ascii: "{"), UInt8(ascii: "["):
                weight += 16
                sinceSetOff = 0
            case UInt8(ascii: ":"): weight += last == UInt8(ascii: "\"") ? 64 + 2 * sinceSetOff : 1
            case UInt8(ascii: "\\"): weight += 32
            default: weight += byte < 0x80 ? 1 : 8
            }
            last = byte
        }
        return weight
    }

    /// Whether everything reported of a home can be used as it came.
    private func isUsable(_ home: RemoteHome) -> Bool {
        let configs = configs[home.path] ?? [], bridges = bridges?[home.path] ?? []
        return home.path.hasPrefix("/")
            && [home.path, realHomes?[home.path] ?? home.path, home.user].allSatisfy(Self.isPlain)
            && configs.allSatisfy { Self.isWord($0.tool) && Self.isPath($0.path) && Self.isHash($0.sha256) }
            && bridges.allSatisfy { Self.isPath($0.path) && Self.isHash($0.sha256) }
            && (claudeDirs?[home.path] ?? []).allSatisfy { Self.isPath($0.path) && Self.isWord($0.settings) }
    }

    /// A name that is already one short line with nothing hidden in it, so
    /// what is shown is exactly what is matched.
    private static func isPlain(_ name: String) -> Bool { DisplayText.isLine(name) }

    /// Only its length, and that it can be compared: a path with odd
    /// characters in it is planned as a hand edit, which shows it escaped
    /// (SetupPlanner.proseQuoted).
    private static func isPath(_ path: String) -> Bool {
        path.utf8.count <= maxPathBytes && !path.hasLongRunOfMarks
    }

    /// A sha256 in hex, or none reported. A plan puts it in shell lines.
    private static func isHash(_ hash: String?) -> Bool {
        guard let hash else { return true }
        return hash.utf8.count <= 64 && hash.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }

    /// Leaves each home in `homes` once, by its path and by the realpath
    /// reported for it. Every table here is joined to that list by path, so
    /// a path listed 25,000 times beside 25,000 entries of its own, a reply
    /// well inside `Limits`, had them walked 600 million times over on the
    /// main actor.
    ///
    /// An honest probe names one directory twice when a renamed user's old
    /// home was left as a link to the new one. Both names lead to the same
    /// files, so the one that is its own realpath is kept, else the first.
    ///
    /// Two names that Swift calls equal and a host can tell apart (an accent
    /// composed in one and not in the other) are two homes whose entries
    /// were decoded into one. Whose they are is lost, so neither is used.
    private mutating func keepEachHomeOnce() {
        // By path first, on its own: every copy of a path has the same one
        // realpath, at whatever length the host gave it. Looked up for each
        // copy, that made a reply of a few megabytes minutes of work.
        var seen: Set<ExactName> = []
        var listed: [(home: RemoteHome, real: String)] = []
        for home in homes where seen.insert(ExactName(home.path)).inserted {
            let real = realHomes?[home.path] ?? home.path
            // What is no path is never compared as Swift does it.
            if Self.isPath(home.path), Self.isPath(real) { listed.append((home, real)) } else { homesLeftOut = true }
        }
        let twins = Self.lookalikes(listed.map(\.home.path)), realTwins = Self.lookalikes(listed.map(\.real))
        var places: [ExactName: Int] = [:]
        var kept: [RemoteHome?] = []
        for (home, real) in listed {
            let path = ExactName(home.path), real = ExactName(real)
            let isOne = !twins.contains(path) && !realTwins.contains(real)
            if !isOne { homesLeftOut = true }
            if let place = places[real] {
                if !isOne { kept[place] = nil } else if path == real, kept[place] != nil { kept[place] = home }
            } else {
                places[real] = kept.count
                kept.append(isOne ? home : nil)
            }
        }
        homes = kept.compactMap { $0 }
    }

    /// The names in a list that Swift calls equal to another one there and a
    /// host doesn't. To find them each is looked up as a String, which is
    /// done here and nowhere else.
    private static func lookalikes(_ names: [String]) -> Set<ExactName> {
        var met = Set<String>(minimumCapacity: names.count)
        var alike: Set<ExactName> = []
        for name in names {
            let (isNew, first) = met.insert(name)
            if !isNew, ExactName(first) != ExactName(name) { alike.formUnion([ExactName(first), ExactName(name)]) }
        }
        return alike
    }

    /// Whether this view shows root's installed helper to be the one with
    /// this hash. A root view had through the narrow sudo rule is that
    /// helper's own word: it reports its own hash, and the hash of the
    /// installed file, which root can read. This build's helper always says
    /// one or the other, so a view that says neither, or anything else,
    /// comes from some other one.
    func hasRootHelper(_ digest: String?) -> Bool {
        let said = [selfSHA256] + helper.filter { $0.path == HelperLaunch.rootHelperPath }.map(\.sha256)
        return digest != nil && said.contains(digest) && said.allSatisfy { $0 == nil || $0 == digest }
    }

    /// The probe's own failure report: `{"ok": false, "error": ...}`. Read
    /// before the full decode, which would only say a field was missing.
    struct Envelope: Decodable {
        var ok: Bool
        var error: String?
        /// Sent even on failure, so an old python reads as too old.
        var python: String?
    }
}

private extension RemoteProcessRecord {
    /// What setup asks of a process: whose it is, which agent, and whether
    /// it is in a tmux pane or is a server that takes answers without one.
    /// The rest (its arguments, folder and open files) is its owner's own
    /// text, at any length, and nothing here reads it.
    ///
    /// Its owner's name is shown, and compared only with the login user's.
    /// That one is plain, so a name that isn't can't have been equal to it,
    /// and calling its owner unknown, as a row does, changes no answer.
    /// Refusing the reply over it would let one odd process cost everybody
    /// the check.
    var forSetup: RemoteProcessRecord {
        RemoteProcessRecord(
            pid: pid, ppid: ppid, user: DisplayText.isLine(user) ? user : RemoteHome.unnamedOwner, comm: comm, args: "",
            cwd: "", tty: "", pane: pane, open: [], openFailed: openFailed, isServer: isServer)
    }
}
