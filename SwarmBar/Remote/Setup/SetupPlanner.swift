import Foundation

/// One change the setup sheet lists, and the helper makes, on a host.
struct PlannedChange: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        /// Replace the file's whole contents, or create it with `mode`.
        case write(newText: String, mode: Int)
        /// Delete one of SwarmBar's own bridge files.
        case remove
        /// Nothing is sent. A person has to make this change, and
        /// `description` says what it is and why SwarmBar can't.
        case byHand
        /// Nothing is sent and nothing is needed: `description` says why
        /// this tool is left out.
        case skipped
    }

    var tool: AgentTool?
    /// The realpath on the host.
    var path: String
    /// The sha256 the file must have before the write, or "absent" for a
    /// file that must not exist yet. Empty where nothing is checked: a
    /// removal, or a change that is never sent.
    var expectSHA256: String
    var action: Action
    /// The sheet's line, e.g. "Add 4 hook entries to /root/.claude/settings.json".
    var description: String
    /// Indexes of earlier changes in the same plan that must end done
    /// before this one is made: a config waits for the bridge file it
    /// names, and an undo's removal waits for the config that named it.
    var dependsOn: [Int] = []
    /// The home the file is in. A file created there by root must be
    /// handed to that home's owner.
    var home: RemoteHome? = nil

    /// Whether the helper is asked to make this change at all.
    var isSent: Bool {
        switch action {
        case .write, .remove: true
        case .byHand, .skipped: false
        }
    }
}

struct SetupPlan: Equatable, Sendable {
    var changes: [PlannedChange]
    /// The helper goes in as part of the setup command, because nothing
    /// else can put root's copy in place without passwordless sudo.
    var installHelper: Bool
    /// Who gets the narrow sudo rule. Only ever set through the setup
    /// command, which a person runs with their own password.
    var sudoersUser: String?
    var watchAs: WatchAs = .everyUser
    /// Where `install_helper` puts the helper: root's copy when every user
    /// is watched, the login user's own otherwise. The helper refuses any
    /// other destination.
    var helperDestination: String = HelperLaunch.rootHelperPath
    /// The host's `platform.system()`, which picks the prompt's base64 flag.
    var system: String = "Linux"
    /// Whether the setup command runs `apply` under sudo.
    var useSudo: Bool = false
    /// The plan covers only what the login user could see of a host whose
    /// every user is watched: the narrow sudo rule is not there yet, so the
    /// other homes were never looked at. Probe again once it is.
    var isPartial: Bool = false
    /// The account that pastes the setup command or the prompt.
    var loginUser: String? = nil
    /// Nothing is planned for some home that is watched: what the probe said
    /// of it can't be used (ProbeResult.homesLeftOut), or it lists too much.
    /// A plan with nothing left to do is then not a host with nothing to do.
    var homesLeftOut: Bool = false
    /// For each OpenCode config whose permission rules are still as an
    /// earlier version of SwarmBar may have sorted them, the change that
    /// puts them back in its backup's order. OpenCode follows the last rule
    /// that matches. Kept out of `changes`, since sorted can also be the
    /// order the person wants: they are told, and `restoringOrder` is their
    /// say-so.
    var orderRestores: [PlannedChange] = []
    /// The configs `changes` lists as a hand edit because only a person can
    /// put their rules back.
    var ordersByHand: Set<String> = []

    /// Every config whose permission rules may still be as an earlier version
    /// sorted them, which the sheet says beside "Restore order" or in a hand
    /// edit.
    var sortedConfigs: Set<String> { ordersByHand.union(orderRestores.map(\.path)) }

    /// Whether a home belongs to `loginUser`.
    func isLogins(_ home: RemoteHome) -> Bool { loginUser.map(home.isOwned) ?? false }

    /// Whether an undo has nothing left to take out, for SwarmBar or for the
    /// person. A config listed only because its rules are theirs to put back
    /// holds nothing up: none of SwarmBar is left in it, and the order may be
    /// the one they want. Listed a second time, it still names a bridge file.
    var leavesNothingToRemove: Bool {
        var orders = ordersByHand
        return changes.allSatisfy { change in
            change.action == .skipped || (change.action == .byHand && orders.remove(change.path) != nil)
        }
    }

    /// This plan with the order put back too in the configs at these paths,
    /// which are the ones the person was told of when they asked. Any other
    /// stays in `orderRestores` until they have been told of it as well: it
    /// can be root's or another account's policy. A config the plan already
    /// writes is still written once, against one hash, with both in it.
    func restoringOrder(only asked: Set<String>) -> SetupPlan {
        var plan = self
        plan.orderRestores = orderRestores.filter { !asked.contains($0.path) }
        var sentAt: [ExactName: Int] = [:]
        for (index, change) in changes.enumerated() where change.isSent { sentAt[ExactName(change.path)] = index }
        for restore in orderRestores where asked.contains(restore.path) {
            if let index = sentAt[ExactName(restore.path)] {
                plan.changes[index].action = restore.action
                plan.changes[index].description = restore.description
            } else {
                plan.changes.append(restore)
            }
        }
        return plan
    }
}

/// The three remote bridge files, as this build bundles them.
struct BundledBridges: Equatable, Sendable {
    var claudeHook: String
    var kimiHook: String
    var openCodePlugin: String

    /// This app's own, read once.
    static let inApp = load()

    static func load(from bundle: Bundle = .main) -> BundledBridges? {
        func text(_ name: String, _ ext: String) -> String? {
            bundle.url(forResource: name, withExtension: ext)
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        guard let claude = text("swarmbar-remote-hook", "sh"),
              let kimi = text("swarmbar-remote-kimi-hook", "sh"),
              let plugin = text("swarmbar-remote-opencode", "js")
        else { return nil }
        return BundledBridges(claudeHook: claude, kimiHook: kimi, openCodePlugin: plugin)
    }

    /// Where a tool's bridge file is in a home, nil for one with none.
    static func path(for tool: AgentTool, home: String) -> String? {
        switch tool {
        case .claudeCode: SetupPlanner.claudeScript(home: home)
        case .kimiCode, .bearCode: SetupPlanner.kimiScript(home: home)
        case .openCode: SetupPlanner.plugin(home: home)
        case .codex, .grokBuild, .antigravity: nil
        }
    }

    /// The sha256 that file has once this build has set it up.
    func sha256(for tool: AgentTool) -> String? {
        let text: String? = switch tool {
        case .claudeCode: claudeHook
        case .kimiCode, .bearCode: kimiHook
        case .openCode: openCodePlugin
        case .codex, .grokBuild, .antigravity: nil
        }
        return text.map { HelperInstaller.sha256(Data($0.utf8)) }
    }
}

/// Turns a host probe into exactly the config changes its approvals need,
/// or into their undo. Pure, so every case is tested against synthetic
/// probes. The texts come from the same transforms the local toggles use,
/// with the remote family, so the two families never touch each other's
/// entries.
enum SetupPlanner {
    enum PlanError: Error, Equatable, LocalizedError {
        /// The probe listed no home to plan for. Could not look, which must
        /// not plan as nothing to do.
        case noHome(user: String)

        var errorDescription: String? {
            switch self {
            case .noHome(let user): "SwarmBar found no home to set up for \(user)."
            }
        }
    }

    static let absent = "absent"
    /// The most changes one plan holds, far above an honest host's. The host
    /// decides how many homes and profiles it lists, and the plan, its sheet
    /// and both artifacts are built on the main actor.
    static let maxChanges = 4096
    /// The most configs and profiles a home is planned with, far above an
    /// honest one: the helper lists at most 32 profiles of a home, though
    /// one from before that limit lists them all.
    static let maxHomeEntries = 256

    /// Why an OpenCode config is a hand edit: comments, which SwarmBar does
    /// not read, or a plugin list it cannot be sure to change rightly.
    static let openCodeRefusal = "has comments or a plugin list that isn't plain names, or two plugin lists"
    /// Of Claude Code's settings: a mistake in them, as a rule, or something
    /// JSON allows that would not come out as it went in.
    static let claudeRefusal = "isn't JSON that SwarmBar can edit"
    /// Agent configs can hold provider keys, so a new one is private.
    static let configMode = 0o600
    static let scriptMode = 0o700
    static let pluginMode = 0o600

    static func claudeScript(home: String) -> String { "\(home)/.swarmbar/swarmbar-remote-hook.sh" }
    static func kimiScript(home: String) -> String { "\(home)/.swarmbar/swarmbar-remote-kimi-hook.sh" }
    static func plugin(home: String) -> String { "\(home)/.config/opencode/plugins/swarmbar-remote.js" }
    static func pluginSpec(home: String) -> String { "file://\(plugin(home: home))" }
    /// Where those three are in a home: SwarmBar's own files, where no agent
    /// keeps a config.
    static func bridgePaths(home: String) -> [String] {
        [claudeScript(home: home), kimiScript(home: home), plugin(home: home)]
    }
    static func isBridge(_ path: String) -> Bool { bridgePaths(home: "").contains(where: path.hasSuffix) }

    /// The Kimi family, each with the helper's tool name and config dir.
    private static let tomlTools: [(tool: AgentTool, name: String, dir: String)] = [
        (.kimiCode, "kimi", ".kimi-code"),
        (.bearCode, "bearcode", ".bearcode"),
    ]

    /// A change before its dependencies are known by index: `needs` names
    /// the paths of the changes it waits for.
    private struct Pending {
        var change: PlannedChange
        var needs: [String] = []
        /// The bridge file an undo's config change named.
        var names: String? = nil
    }

    /// A config the probe listed. A plan asks several things of an OpenCode
    /// one and of its backup, and what they hold is the host's to choose, so
    /// each is read when it is first asked and only then.
    private final class ListedConfig {
        let file: ProbeResult.ConfigFile
        private(set) lazy var openCode = file.text.map(OpenCodeConfig.init)
        private(set) lazy var openCodeBackup = file.backupText.map(OpenCodeConfig.init)

        init(_ file: ProbeResult.ConfigFile) { self.file = file }
    }

    /// A home a plan is made for, with the configs listed in it.
    private typealias PlannedHome = (home: RemoteHome, configs: [ListedConfig])

    /// `loginEUID` and `loginUser` are the euid and name from the login
    /// user's own probe, the account that will paste the setup command, and
    /// `loginSudoOK` whether that account has passwordless sudo. Pass all
    /// three whenever `probe` is root's view, whose own answers say nothing
    /// about who logs in. nil means `probe` is the login user's own.
    /// `helperSHA256` is this build's helper, which root's installed copy
    /// must be; without it, no copy is taken to be current.
    static func plan(
        probe: ProbeResult, watchAs: WatchAs, bundled: BundledBridges, kimiEvents: [String: [String]],
        loginEUID: Int? = nil, loginUser: String? = nil, loginSudoOK: Bool? = nil, helperSHA256: String? = nil
    ) throws -> SetupPlan {
        let othersView = isOthersView(probe, loginEUID)
        // Root's view without passwordless sudo is the narrow rule's, so the
        // helper is installed already, and nothing but this command ever
        // replaces it: SwarmBar's own push needs that sudo, and the rule only
        // lets the login run the file. Left out, an old helper kept running
        // as root with every flaw that has been fixed since.
        let oldHelper = watchAs == .everyUser && othersView && loginSudoOK != true
            && !probe.hasRootHelper(helperSHA256)
        // That helper is also who names the homes, so its naming none is no
        // reason to keep it.
        let watched = oldHelper && probe.homes.isEmpty ? [] : try watchedHomes(probe, watchAs)
        let homes = homesToPlan(watched, probe)
        let owners = fileOwners(probe, watched)
        var bridges: [Pending] = []
        var configs: [Pending] = []
        var seen = Seen()
        var planned: [PlannedHome] = []
        // Once, and not again for every home a host lists.
        let claudeHash = bundled.sha256(for: .claudeCode), kimiHash = bundled.sha256(for: .kimiCode),
            pluginHash = bundled.sha256(for: .openCode)

        for home in homes {
            let listed = (probe.configs[home.path] ?? []).map(ListedConfig.init)
            let firstBridge = bridges.count, firstConfig = configs.count
            defer {
                for index in firstBridge..<bridges.count { bridges[index].change.home = home }
                for index in firstConfig..<configs.count { configs[index].change.home = home }
            }
            let tools = Set(toolList(probe.tools[home.path]))
            let reported = probe.bridges?[home.path] ?? []
            let spellings = homeSpellings(home, probe)
            // A file several homes share is planned once, from the home
            // whose owner owns it: that is where it was readable, and its
            // bridge path is the one that home's agents run.
            let own = listed.filter { config in
                guard let key = Seen.key(config.file) else { return true }
                return owners[key] == ExactName(home.path)
            }
            let files = own.map(\.file)

            if tools.contains(.claudeCode) {
                let script = claudeScript(home: home.path)
                // Every settings file there is, and one to create for each
                // used profile that has none. Never a guessed ~/.claude: a
                // profile the probe did not report is not known to exist.
                //
                // Only a path inside this home. A .claude* name can be a
                // link to another account's profile, and planned from here
                // that account's settings would run this home's script as
                // them. Such a path is not this home's to plan at all, so it
                // is dropped rather than claimed, and the home that owns it
                // still plans it with its own script.
                var targets: [(file: ProbeResult.ConfigFile?, path: String, relative: String)] = []
                for file in files where file.tool == "claude" {
                    if let relative = relative(file.path, under: spellings) {
                        targets.append((file, file.path, relative))
                    }
                }
                for dir in probe.claudeDirs?[home.path] ?? [] where dir.settings == "missing" {
                    let path = "\(dir.path)/settings.json"
                    if let relative = relative(path, under: spellings) {
                        targets.append((nil, path, relative))
                    }
                }
                for target in targets {
                    let events = ClaudeHookTransform.events.map(\.name)
                    let change = configChange(
                        tool: .claudeCode, file: target.file, path: target.path, relative: target.relative,
                        seed: "{}\n", seen: &seen,
                        description: "Add \(events.count) hook entries to \(target.path)",
                        instruction: "Add hooks for \(list(events)) that run bash '\(script)' <event>.",
                        refusal: claudeRefusal
                    ) { try ClaudeHookTransform.install($0, scriptPath: script, family: .remote) }
                    if let change { configs.append(Pending(change: change, needs: [script])) }
                }
                if let change = bridgeChange(.claudeCode, script, bundled.claudeHook, claudeHash, scriptMode,
                                             "Claude Code hook script", reported) {
                    bridges.append(Pending(change: change))
                }
            }

            var kimiScriptNeeded = false
            let kimiScriptPath = kimiScript(home: home.path)
            for family in tomlTools where tools.contains(family.tool) {
                let file = files.first { $0.tool == family.name }
                let usual = "\(home.path)/\(family.dir)/config.toml"
                if let file, outside(file, spellings, usual: usual, tool: family.tool, seen: &seen, into: &configs) {
                    continue
                }
                let path = file?.path ?? usual
                let (events, leftOut) = acceptedEvents(for: family.tool, kimiEvents)
                if events.isEmpty {
                    // Never an empty list: install with no events removes
                    // the block, and a build that takes none of these has
                    // nothing SwarmBar can register.
                    if seen.first(path, file) {
                        configs.append(Pending(change: PlannedChange(
                            tool: family.tool, path: path, expectSHA256: "", action: .skipped,
                            description: "Skipped \(path): this \(family.tool.label) build accepts none of SwarmBar's hook events")))
                    }
                    continue
                }
                kimiScriptNeeded = true
                var description = "Add \(events.count) hook entries to \(path)"
                if !leftOut.isEmpty {
                    description += ". Left out because this build doesn't accept "
                        + (leftOut.count == 1 ? "it" : "them") + ": " + leftOut.joined(separator: ", ")
                }
                let change = configChange(
                    tool: family.tool, file: file, path: path, relative: relative(path, under: spellings),
                    seed: "", seen: &seen, description: description,
                    instruction: "Add [[hooks]] entries for \(list(events.map(\.name))) that run '\(kimiScriptPath)' <event>.",
                    refusal: "can't be edited"
                ) { TomlHooksTransform.install($0, scriptPath: kimiScriptPath, family: .remote, events: events) }
                if let change { configs.append(Pending(change: change, needs: [kimiScriptPath])) }
            }
            // One script serves both tools.
            if kimiScriptNeeded, let change = bridgeChange(
                .kimiCode, kimiScriptPath, bundled.kimiHook, kimiHash, scriptMode, "Kimi hook script", reported) {
                bridges.append(Pending(change: change))
            }

            if tools.contains(.openCode) {
                let pluginPath = plugin(home: home.path)
                let spec = pluginSpec(home: home.path)
                // The .jsonc wins when both exist, as it does for the local toggle.
                let opencode = own.filter { $0.file.tool == "opencode" }
                let config = opencode.first { $0.file.path.hasSuffix(".jsonc") } ?? opencode.first
                let file = config?.file
                let usual = "\(home.path)/.config/opencode/opencode.json"
                let leadsOut = file.map {
                    outside($0, spellings, usual: $0.path.hasSuffix(".jsonc") ? usual + "c" : usual,
                            tool: .openCode, seen: &seen, into: &configs)
                } ?? false
                if !leadsOut {
                    let path = file?.path ?? usual
                    let change = configChange(
                        tool: .openCode, file: file, path: path, relative: relative(path, under: spellings),
                        seed: "{}\n", seen: &seen,
                        description: "Add the SwarmBar plugin to \(path)",
                        instruction: "Add \"\(spec)\" to its \"plugin\" list.",
                        refusal: openCodeRefusal
                    ) { text in
                        try OpenCodeConfigTransform.install(
                            config?.openCode ?? OpenCodeConfig(text), pluginSpec: spec, family: .remote)
                    }
                    if let change { configs.append(Pending(change: change, needs: [pluginPath])) }
                    if let change = bridgeChange(.openCode, pluginPath, bundled.openCodePlugin, pluginHash,
                                                 pluginMode, "OpenCode plugin", reported) {
                        bridges.append(Pending(change: change))
                    }
                }
            }
            // A whole home or none of it, so no config is left without the
            // file it names.
            guard bridges.count + configs.count <= maxChanges else {
                bridges.removeSubrange(firstBridge...)
                configs.removeSubrange(firstConfig...)
                break
            }
            planned.append((home, listed))
        }

        // Bridge files first, so no config is written before the file it names.
        var paths = Set<ExactName>()
        let uniqueBridges = bridges.filter { paths.insert(ExactName($0.change.path)).inserted }
        var all = uniqueBridges + configs
        markUnwritablePaths(&all)
        // Never wire a config to a bridge file SwarmBar could not check.
        // By path, as changes turn into hand edits, so the list is walked
        // once rather than once for every change.
        var byHand = Set(all.filter { $0.change.action == .byHand }.map { ExactName($0.change.path) })
        for index in all.indices where all[index].change.isSent {
            guard let bridge = all[index].needs.first(where: { byHand.contains(ExactName($0)) }) else { continue }
            byHand.insert(ExactName(all[index].change.path))
            all[index].change.action = .byHand
            all[index].change.description = "Edit by hand: \(all[index].change.path) would run \(proseQuoted(bridge)), "
                + "which SwarmBar couldn't check. Sort that file out first, then set this host up again."
        }
        let narrow = watchAs == .everyUser && !probe.sudoOK && !othersView
        let rootLogin = (loginEUID ?? probe.euid) == 0
        // Root's view names root, never the login user.
        let login = loginUser ?? (loginEUID == nil ? probe.user : nil)
        let changes = linked(all)
        let orders = ruleOrders(probe, planned, owners, changes)
        return SetupPlan(
            changes: changes + orders.byHand,
            installHelper: narrow || oldHelper,
            // A root login has no use for a rule that lets it run its own
            // helper, and needs no sudo to run apply.
            sudoersUser: narrow && !rootLogin ? login : nil,
            watchAs: watchAs,
            helperDestination: helperDestination(homes: watched, watchAs: watchAs),
            system: probe.system,
            useSudo: watchAs == .everyUser && !rootLogin,
            isPartial: narrow && !rootLogin,
            loginUser: login,
            homesLeftOut: watched.isEmpty || planned.count < watched.count
                || (watchAs == .everyUser && probe.homesLeftOut),
            orderRestores: orders.restores,
            ordersByHand: Set(orders.byHand.map(\.path)))
    }

    /// The `.remote` uninstall for every config that names a remote bridge,
    /// then the bridge files themselves, each after the configs that named
    /// it. Local entries are never touched.
    /// `loginEUID` and `loginUser` as for `plan`.
    static func undoPlan(
        probe: ProbeResult, watchAs: WatchAs, loginEUID: Int? = nil, loginUser: String? = nil
    ) throws -> SetupPlan {
        let watched = try watchedHomes(probe, watchAs)
        let homes = homesToPlan(watched, probe)
        let owners = fileOwners(probe, watched)
        var configs: [Pending] = []
        var removals: [Pending] = []
        var seen = Seen()
        var planned: [PlannedHome] = []

        for home in homes {
            let listed = (probe.configs[home.path] ?? []).map(ListedConfig.init)
            let firstConfig = configs.count, firstRemoval = removals.count
            let tools = Set(toolList(probe.tools[home.path]))
            let installed = Set(toolList(probe.installed[home.path]))
            let unknown = Set(toolList(probe.installedUnknown[home.path]))
            let relevant = tools.union(installed).union(unknown)
            let reported = probe.bridges?[home.path]
            let bridges: [(path: String, users: Set<AgentTool>)] = [
                (claudeScript(home: home.path), [.claudeCode]),
                (kimiScript(home: home.path), [.kimiCode, .bearCode]),
                (plugin(home: home.path), [.openCode]),
            ]
            // The probe says which bridge files are there. Without that
            // report, any tool that could have used one counts.
            func isThere(_ bridge: (path: String, users: Set<AgentTool>)) -> Bool {
                guard let reported else { return !relevant.isDisjoint(with: bridge.users) }
                return reported.contains { $0.path == bridge.path && ($0.sha256 != nil || $0.unreadable == true) }
            }
            let spellings = homeSpellings(home, probe)
            for config in listed {
                let file = config.file
                if let key = Seen.key(file), owners[key] != ExactName(home.path) { continue }
                // A config outside this home is another home's, or nobody's
                // that SwarmBar set up from here.
                guard let relative = relative(file.path, under: spellings),
                      let tool = ProbeResult.tool(named: file.tool),
                      let named = bridges.first(where: { $0.users.contains(tool) })
                else { continue }
                let bridge = named.path
                var undone: Result<String, any Error>?
                if let text = file.text, file.sha256 != nil {
                    do {
                        // Nil for a config that names none of the bridges.
                        guard let left = try undo(config, text, tool) else { continue }
                        undone = .success(left)
                    } catch {
                        undone = .failure(error)
                    }
                } else if !installed.contains(tool) && !unknown.contains(tool)
                            && !(tool == .claudeCode && file.sha256 != nil && isThere(named)) {
                    // Unreadable, and nothing says SwarmBar was ever set up
                    // here. Not so for a Claude Code config with a hash: the
                    // helper did read that one, and its text was too long to
                    // send or was left out here (ProbeResult.usable). The
                    // helper calls Claude Code set up only where every
                    // profile has the hooks. Where another has none, this
                    // one may still run the script the undo would delete.
                    continue
                }
                let (description, instruction, refusal): (String, String, String) = switch tool {
                case .claudeCode:
                    ("Remove SwarmBar's hook entries from \(file.path)",
                     "Remove the hooks that run \(bridge).", claudeRefusal)
                case .openCode:
                    ("Remove the SwarmBar plugin from \(file.path)",
                     "Remove \"file://\(bridge)\" from its \"plugin\" list.", openCodeRefusal)
                default:
                    ("Remove SwarmBar's hook entries from \(file.path)",
                     "Remove the [[hooks]] entries that run \(bridge).", "can't be edited")
                }
                let change = configChange(
                    tool: tool, file: file, path: file.path, relative: relative, seed: nil, seen: &seen,
                    description: description,
                    instruction: instruction + " Then delete \(bridge).", refusal: refusal
                ) { text in try undone?.get() ?? text }
                guard var change else { continue }
                change.home = home
                configs.append(Pending(change: change, names: bridge))
            }

            for bridge in bridges where isThere(bridge) {
                removals.append(Pending(change: PlannedChange(
                    tool: bridge.users.count == 1 ? bridge.users.first : .kimiCode, path: bridge.path,
                    expectSHA256: "", action: .remove, description: "Remove \(bridge.path)", home: home)))
            }
            guard configs.count + removals.count <= maxChanges else {
                configs.removeSubrange(firstConfig...)
                removals.removeSubrange(firstRemoval...)
                break
            }
            planned.append((home, listed))
        }
        // A bridge file stays while a config that names it needs a hand
        // edit, decided only once every hand edit is known: OpenCode will
        // not start with a plugin entry whose file is gone.
        markUnwritablePaths(&configs)
        let keep = Set(configs.filter { $0.change.action == .byHand }.compactMap { $0.names.map(ExactName.init) })
        var paths = Set<ExactName>()
        var kept = removals.filter {
            let path = ExactName($0.change.path)
            return !keep.contains(path) && paths.insert(path).inserted
        }
        var naming: [ExactName: [String]] = [:]
        for config in configs {
            if let names = config.names { naming[ExactName(names), default: []].append(config.change.path) }
        }
        for index in kept.indices {
            kept[index].needs = naming[ExactName(kept[index].change.path)] ?? []
        }
        markUnwritablePaths(&kept)
        let rootLogin = (loginEUID ?? probe.euid) == 0
        let changes = linked(configs + kept)
        let orders = ruleOrders(probe, planned, owners, changes)
        return SetupPlan(
            changes: changes + orders.byHand, installHelper: false, sudoersUser: nil, watchAs: watchAs,
            helperDestination: helperDestination(homes: watched, watchAs: watchAs), system: probe.system,
            useSudo: watchAs == .everyUser && !rootLogin,
            isPartial: watchAs == .everyUser && !probe.sudoOK && !rootLogin && !isOthersView(probe, loginEUID),
            loginUser: loginUser ?? (loginEUID == nil ? probe.user : nil),
            homesLeftOut: planned.count < watched.count || (watchAs == .everyUser && probe.homesLeftOut),
            orderRestores: orders.restores,
            ordersByHand: Set(orders.byHand.map(\.path)))
    }

    /// Whether `probe` is another account's view than the login user's:
    /// root's, had through sudo or the narrow rule. Its `sudoOK` is that
    /// account's own `sudo -n true`, which says nothing about the login,
    /// and the view exists only because sudo or the rule already works for
    /// the login, so it never plans the rule again or reads as partial. Read
    /// as the login's, root failing its own sudo (no sudoers entry for root,
    /// a PAM step) put the rule on a plan covering every home.
    private static func isOthersView(_ probe: ProbeResult, _ loginEUID: Int?) -> Bool {
        guard let loginEUID else { return false }
        return probe.euid != loginEUID
    }

    /// The tool a kimi_events key names: its binary's path, or the BearCode
    /// bundle that agent_name recognizes.
    static func kimiTool(forBinary binary: String) -> AgentTool? {
        let name = (binary as NSString).lastPathComponent
        if name == "bearcode" || binary.contains("bearcode-cli/") { return .bearCode }
        if name == "kimi" || name == "kimi-code" { return .kimiCode }
        return nil
    }

    /// Whether every character of a path is one a person can see. A path
    /// holding a newline or another control character would turn the
    /// prompt's shell lines into something else, so it is never sent.
    static func isPrintable(_ path: String) -> Bool {
        path.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
                false
            default:
                true
            }
        }
    }

    /// Whether a host-reported path may go into the setup's shell lines at
    /// all. A watched user names the folders in their own home, so a path
    /// is planned as a sent change only when every scalar is on a
    /// conservative list: ASCII letters and digits, a few punctuation marks
    /// that mean nothing inside single quotes, and letters and digits from
    /// other scripts. Quotes, backslashes, `$`, backticks, combining marks,
    /// format scalars and anything else make it a hand edit, so quoting
    /// never has to be right about them.
    static func isShellSafe(_ path: String) -> Bool {
        !path.isEmpty && path.unicodeScalars.allSatisfy { scalar in
            if scalar.isASCII {
                switch scalar {
                case "a"..."z", "A"..."Z", "0"..."9", "/", ".", "_", "-", "+", ",", "@", ":", "~", "%", "=", " ":
                    return true
                default:
                    return false
                }
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber:
                return true
            default:
                return false
            }
        }
    }

    /// A path for prose: as it is when isShellSafe, otherwise in double
    /// quotes with every scalar outside printable ASCII escaped, so a
    /// hostile name reaches no reader as anything but visibly quoted data.
    static func proseQuoted(_ path: String) -> String {
        if isShellSafe(path) { return path }
        return "\"" + path.unicodeScalars.map { $0.escaped(asASCII: true) }.joined() + "\""
    }

    // MARK: Which home a path is in

    /// The spellings a home's files can be reported under. The probe names
    /// every file by its realpath, so beside the path it names the home by
    /// there is the realpath it reports for it, and on Darwin the /private
    /// form of a home under /var, which is what a helper from before that
    /// report resolves root's /var/root to.
    static func homeSpellings(_ home: RemoteHome, _ probe: ProbeResult) -> [String] {
        var spellings = [home.path]
        if let real = probe.realHomes?[home.path] { spellings.append(real) }
        if probe.system == "Darwin", home.path.hasPrefix("/var/") {
            spellings.append("/private" + home.path)
        }
        return spellings
    }

    /// `path` relative to the first spelling it lies strictly beneath,
    /// compared a whole component at a time so /home/ab is never inside
    /// /home/a, or nil when it lies beneath none. A path that is not
    /// absolute, or holds a "." or ".." component, is in no home. By bytes,
    /// as the helper compares them (ExactName).
    static func relative(_ path: String, under spellings: [String]) -> String? {
        guard let parts = components(path) else { return nil }
        for spelling in spellings {
            guard let base = components(spelling), parts.count > base.count,
                  zip(parts, base).allSatisfy({ $0.elementsEqual($1) })
            else { continue }
            return parts.dropFirst(base.count).map { String(Substring($0)) }.joined(separator: "/")
        }
        return nil
    }

    private static func components(_ path: String) -> [Substring.UTF8View]? {
        guard path.utf8.first == UInt8(ascii: "/") else { return nil }
        let parts = path.utf8.split(separator: UInt8(ascii: "/"))
        guard !parts.contains(where: { $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }) else { return nil }
        return parts
    }

    /// Whether a config's place in its home is one the helper's write
    /// allowlist (ALLOWED in swarmbar-helper.py) accepts for this tool.
    static func isConfigShape(_ relative: String, tool: AgentTool) -> Bool {
        switch tool {
        case .claudeCode:
            let parts = relative.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            return parts.count == 2 && parts[1].elementsEqual("settings.json".utf8)
                && parts[0].starts(with: ".claude".utf8) && !isBackupName(String(Substring(parts[0])))
        case .kimiCode: return relative == ".kimi-code/config.toml"
        case .bearCode: return relative == ".bearcode/config.toml"
        case .openCode:
            return relative == ".config/opencode/opencode.json" || relative == ".config/opencode/opencode.jsonc"
        case .codex, .grokBuild, .antigravity: return false
        }
    }

    /// The helper's own test for a backup-looking .claude* name
    /// (is_backup_name), which neither discovery nor a write accepts. By
    /// bytes: python finds a "~" with an accent on it too, and Characters
    /// took most of the time a plan with long accented names in it took.
    static func isBackupName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        let markers = ["backup", ".bak", "-bak", ".pre-", ".old", "-old", ".copy", "~"]
        return markers.contains { (marker: String) in strstr(lowered, marker) != nil }
    }

    /// For a config the probe listed under a home at a path outside it:
    /// the home's own link leads out of the home, so the file there is not
    /// this home's to write. Lists it as skipped, by the usual path the
    /// link sits at rather than the path it leads to, and returns true.
    /// Returns false for a file inside the home, which is planned as usual.
    private static func outside(
        _ file: ProbeResult.ConfigFile, _ spellings: [String], usual: String, tool: AgentTool,
        seen: inout Seen, into configs: inout [Pending]
    ) -> Bool {
        guard relative(file.path, under: spellings) == nil else { return false }
        if seen.first(usual, nil) {
            configs.append(Pending(change: PlannedChange(
                tool: tool, path: usual, expectSHA256: "", action: .skipped,
                description: "Skipped \(proseQuoted(usual)): it leads outside its home, so SwarmBar won't change it")))
        }
        return true
    }

    // MARK: Pieces

    /// Every home for every user, or the login user's own. Either way an
    /// empty list is an error, never a plan with nothing in it.
    private static func watchedHomes(_ probe: ProbeResult, _ watchAs: WatchAs) throws -> [RemoteHome] {
        let homes = switch watchAs {
        case .everyUser: probe.homes
        case .loginUser: probe.homes.filter { $0.isOwned(by: probe.user) }
        }
        guard !homes.isEmpty else { throw PlanError.noHome(user: probe.user) }
        return homes
    }

    /// The watched homes a plan is made for, in the order to take them. One
    /// that lists more than `maxHomeEntries` is left out: its owner chooses
    /// how many there are, and one account's 4,200 empty profiles once cost
    /// the host its whole plan, root's helper included. As listed, unless
    /// they could come to more than a plan holds. Then the smallest go
    /// first, so that a large one never crowds out the rest, and those there
    /// was no room for get their turn once these need nothing.
    private static func homesToPlan(_ watched: [RemoteHome], _ probe: ProbeResult) -> [RemoteHome] {
        let sized = watched.map { home in
            (home: home, entries: (probe.configs[home.path]?.count ?? 0) + (probe.claudeDirs?[home.path]?.count ?? 0))
        }.filter { $0.entries <= maxHomeEntries }
        // Beside its entries, three bridge files and a config to create for
        // each of the three tools that have only one.
        let most = sized.reduce(0) { $0 + $1.entries + 6 }
        return (most <= maxChanges ? sized : sized.sorted { $0.entries < $1.entries }).map(\.home)
    }

    /// For each (dev, ino) the watched homes share, the home to plan it
    /// from: the first where the probe could read it, since the probe reads
    /// a config only where the home's owner owns it, else the first at all.
    private static func fileOwners(_ probe: ProbeResult, _ homes: [RemoteHome]) -> [String: ExactName] {
        var owners: [String: ExactName] = [:]
        for readable in [true, false] {
            for home in homes {
                for file in probe.configs[home.path] ?? [] where (file.sha256 != nil) == readable {
                    if let key = Seen.key(file), owners[key] == nil { owners[key] = ExactName(home.path) }
                }
            }
        }
        return owners
    }

    private static func helperDestination(homes: [RemoteHome], watchAs: WatchAs) -> String {
        switch watchAs {
        case .everyUser: HelperLaunch.rootHelperPath
        case .loginUser: "\(homes.first?.path ?? "~")/.swarmbar/swarmbar-helper"
        }
    }

    private static func toolList(_ names: [String]?) -> [AgentTool] {
        (names ?? []).compactMap(ProbeResult.tool(named:))
    }

    /// The events every probed build of this tool accepts, in the order
    /// SwarmBar writes them, and the ones left out. Several builds of one
    /// tool get only what all of them accept, since one config can be read
    /// by any of them.
    ///
    /// A key that names no Kimi-family binary is ignored, and a tool with
    /// no recognised key gets the full list. That is safe: the full list
    /// is exactly what the local toggle writes on every Kimi and BearCode
    /// build, and every name in it is in both engines' event enums
    /// (TurnStarted, the one that is not, is deliberately left out of it).
    /// Narrowing only protects a build the probe has actually shown to
    /// reject a name.
    private static func acceptedEvents(
        for tool: AgentTool, _ kimiEvents: [String: [String]]
    ) -> (kept: [(name: String, timeout: Int?)], leftOut: [String]) {
        let builds = kimiEvents.filter { kimiTool(forBinary: $0.key) == tool }.map { Set($0.value) }
        guard let first = builds.first else { return (TomlHooksTransform.events, []) }
        let accepted = builds.dropFirst().reduce(first) { $0.intersection($1) }
        let kept = TomlHooksTransform.events.filter { accepted.contains($0.name) }
        let leftOut = TomlHooksTransform.events.map(\.name).filter { !accepted.contains($0) }
        return (kept, leftOut)
    }

    /// A bridge file's write, against what the probe found there: nothing
    /// when it already holds the bundled bytes, `current` being their hash,
    /// a replacement guarded by its own hash when it differs, a new file
    /// only when it is really absent, and a hand edit when it is there but
    /// could not be read.
    private static func bridgeChange(
        _ tool: AgentTool, _ path: String, _ text: String, _ current: String?, _ mode: Int, _ name: String,
        _ reported: [ProbeResult.BridgeFile]
    ) -> PlannedChange? {
        let found = reported.first { $0.path == path }
        if found?.unreadable == true {
            return PlannedChange(
                tool: tool, path: path, expectSHA256: "", action: .byHand,
                description: "Edit by hand: SwarmBar couldn't read \(path). Delete it, then set this host up again.")
        }
        guard let sha = found?.sha256 else {
            return PlannedChange(tool: tool, path: path, expectSHA256: absent,
                                 action: .write(newText: text, mode: mode),
                                 description: "Install the \(name) at \(path)")
        }
        if sha == current { return nil }
        return PlannedChange(tool: tool, path: path, expectSHA256: sha, action: .write(newText: text, mode: mode),
                             description: "Update the \(name) at \(path)")
    }

    /// One config's change: the transform's text against the bytes the
    /// probe read, or a hand edit when SwarmBar can't make it. nil when
    /// nothing changes, or the file was already planned under another
    /// name. `seed` is the text of a file that does not exist yet; nil
    /// means a missing file needs nothing.
    ///
    /// `relative` is the path within its home. One that is not where the
    /// helper's write allowlist puts this tool's config (a link to a
    /// nested folder, say) is a hand edit: no setup path may write it, so
    /// none is planned to.
    private static func configChange(
        tool: AgentTool, file: ProbeResult.ConfigFile?, path: String, relative: String?, seed: String?,
        seen: inout Seen, description: String, instruction: String, refusal: String,
        transform: (String) throws -> String
    ) -> PlannedChange? {
        guard seen.first(path, file) else { return nil }
        guard let relative, isConfigShape(relative, tool: tool) else {
            return PlannedChange(
                tool: tool, path: path, expectSHA256: "", action: .byHand,
                description: "Edit by hand: SwarmBar writes \(tool.label) settings only where \(tool.label) "
                    + "keeps them in a home, and this one is at \(proseQuoted(path)). \(instruction)")
        }
        guard let file else {
            guard let seed, let text = try? transform(seed) else { return nil }
            return PlannedChange(tool: tool, path: path, expectSHA256: absent,
                                 action: .write(newText: text, mode: configMode), description: description)
        }
        guard let sha = file.sha256, let current = file.text else {
            return PlannedChange(
                tool: tool, path: path, expectSHA256: file.sha256 ?? "", action: .byHand,
                description: "Edit by hand: SwarmBar couldn't read \(path). \(instruction)")
        }
        let text: String
        do {
            text = try transform(current)
        } catch {
            return PlannedChange(tool: tool, path: path, expectSHA256: sha, action: .byHand,
                                 description: "Edit by hand: \(path) \(refusal). \(instruction)")
        }
        if text == current { return nil }
        return PlannedChange(tool: tool, path: path, expectSHA256: sha,
                             action: .write(newText: text, mode: configMode), description: description)
    }

    /// What to do about each OpenCode config whose permission rules are not
    /// in the order their owner gave them: the change that puts them back,
    /// or a hand edit where they changed since or the helper does not write.
    /// One the plan already writes carries that text on, and one it leaves
    /// to the person for its plugin list can still have its rules put back.
    /// Only in the homes the plan covers.
    private static func ruleOrders(
        _ probe: ProbeResult, _ homes: [PlannedHome], _ owners: [String: ExactName], _ changes: [PlannedChange]
    ) -> (restores: [PlannedChange], byHand: [PlannedChange]) {
        var planned: [ExactName: PlannedChange] = [:]
        for change in changes where change.isSent { planned[ExactName(change.path)] = change }
        var restores: [PlannedChange] = []
        var byHand: [PlannedChange] = []
        var seen = Seen()
        for (home, configs) in homes {
            let spellings = homeSpellings(home, probe)
            for config in configs where config.file.tool == "opencode" {
                let file = config.file
                if let key = Seen.key(file), owners[key] != ExactName(home.path) { continue }
                guard file.backupText != nil || file.backupUnreadable == true,
                      let relative = relative(file.path, under: spellings),
                      changes.count + restores.count + byHand.count < maxChanges, seen.first(file.path, file)
                else { continue }
                var now = config.openCode
                var description = "Put the permission rules in \(file.path) back in the order they had before SwarmBar"
                if let change = planned[ExactName(file.path)], case .write(let newText, _) = change.action {
                    now = OpenCodeConfig(newText)
                    description = "\(change.description), and put its permission rules back in the order "
                        + "they had before SwarmBar"
                }
                var order = OpenCodeRuleOrder.of(now, backup: config.openCodeBackup)
                if case .sorted(let restored?) = order {
                    if let sha = file.sha256, isConfigShape(relative, tool: .openCode), isShellSafe(file.path) {
                        restores.append(PlannedChange(
                            tool: .openCode, path: file.path, expectSHA256: sha,
                            action: .write(newText: restored, mode: configMode), description: description, home: home))
                        continue
                    }
                    order = .sorted(restored: nil)
                }
                if let notice = order.notice(proseQuoted(file.path)) {
                    byHand.append(PlannedChange(
                        tool: .openCode, path: file.path, expectSHA256: "", action: .byHand,
                        description: "Edit by hand: \(notice)", home: home))
                }
            }
        }
        return (restores, byHand)
    }

    /// What an undo leaves of a config, or gives back of it, or nil for one
    /// that names no remote bridge.
    private static func undo(_ config: ListedConfig, _ text: String, _ tool: AgentTool) throws -> String? {
        switch tool {
        case .claudeCode:
            try ClaudeHookTransform.undo(text, backup: config.file.backupText, family: .remote)
        case .openCode:
            try OpenCodeConfigTransform.undo(
                config.openCode ?? OpenCodeConfig(text), backup: config.openCodeBackup, family: .remote)
        default:
            TomlHooksTransform.undo(text, backup: config.file.backupText, family: .remote)
        }
    }

    /// A path that is not isShellSafe becomes a hand edit: a control
    /// character, a quote or anything a shell reads specially could turn
    /// the prompt's shell lines into something else. Its description
    /// carries the path quoted and escaped, never as it came.
    private static func markUnwritablePaths(_ pending: inout [Pending]) {
        for index in pending.indices where !isShellSafe(pending[index].change.path) {
            pending[index].change.action = .byHand
            pending[index].change.expectSHA256 = ""
            pending[index].change.description =
                "Edit by hand: SwarmBar won't write a path with control characters or characters a shell treats specially: \(proseQuoted(pending[index].change.path))"
        }
    }

    /// The final list, each change's `needs` turned into the indexes of
    /// the planned writes and removals at those paths.
    private static func linked(_ pending: [Pending]) -> [PlannedChange] {
        var changes = pending.map(\.change)
        // The sent changes at each path, in order, so each change looks up
        // what it waits for rather than scanning the whole list.
        var sentAt: [ExactName: [Int]] = [:]
        for (index, change) in changes.enumerated() where change.isSent {
            sentAt[ExactName(change.path), default: []].append(index)
        }
        for (index, item) in pending.enumerated() {
            // Only earlier changes: the applier goes in order, and a plan
            // is built with what a change waits for ahead of it.
            let waits = Set(item.needs.flatMap { sentAt[ExactName($0)] ?? [] }.filter { $0 < index })
            changes[index].dependsOn = waits.sorted()
        }
        return changes
    }

    /// "A, B and C".
    private static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// Files already planned, by realpath and by (dev, ino), so a file is
    /// planned once however many names reach it.
    private struct Seen {
        var paths = Set<ExactName>()
        var files = Set<String>()

        static func key(_ file: ProbeResult.ConfigFile) -> String? {
            guard let dev = file.dev, let ino = file.ino else { return nil }
            return "\(dev):\(ino)"
        }

        mutating func first(_ path: String, _ file: ProbeResult.ConfigFile?) -> Bool {
            let path = ExactName(path)
            guard !paths.contains(path) else { return false }
            if let file, let key = Self.key(file) {
                guard files.insert(key).inserted else { return false }
            }
            paths.insert(path)
            return true
        }
    }
}
