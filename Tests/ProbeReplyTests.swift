import Foundation
import Testing
@testable import SwarmBar

/// What a probe reply is made into before anything assesses, plans or
/// draws it. The host decides every byte of one. Synthetic hosts, users
/// and paths only.
@Suite("Probe replies")
struct ProbeReplyTests {
    /// A good reply for one login user with Claude set up, changed by
    /// `change` before it is encoded as the helper would send it.
    static func line(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        var reply: [String: Any] = [
            "ok": true, "protocol": 3, "system": "Linux", "python": "3.12.3", "hostname": "devbox",
            "user": "u", "euid": 1000, "sudo_ok": false,
            "homes": [["path": "/home/u", "user": "u"]], "processes": [[String: Any]](), "processes_failed": false,
            "tools": ["/home/u": ["claude"]], "installed": ["/home/u": ["claude"]],
            "installed_unknown": [String: [String]](), "configs": [String: [Any]](),
            "bridges": [String: [Any]](), "claude_dirs": [String: [Any]](), "helper": [Any](), "warnings": [String](),
        ]
        change(&reply)
        return try JSONSerialization.data(withJSONObject: reply) + Data("\n".utf8)
    }

    static func interpret(_ line: Data) -> ProbeRunner.Reply {
        ProbeRunner.interpret(.init(status: 0, stdout: line, stderr: Data(), timedOut: false), alias: "devbox")
    }

    static func answered(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> ProbeResult {
        guard case .answered(let result) = interpret(try line(change)) else {
            throw Refused(reply: interpret(try line(change)))
        }
        return result
    }

    struct Refused: Error { let reply: ProbeRunner.Reply }

    // MARK: Each home once

    @Test func aHomeListedTwiceIsKeptOnce() throws {
        let probe = try Self.answered {
            $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "/home/v", "user": "v"],
                           ["path": "/home/u", "user": "u"], ["path": "/home/u", "user": "someone else"]]
        }
        #expect(probe.homes == [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/home/v", user: "v")])
        #expect(!probe.homesLeftOut)
    }

    /// An honest host lists one directory under two names when a renamed
    /// user's old home was left as a link to the new one. The real one is
    /// kept, whichever comes first, so its bridge files are planned once.
    @Test func twoNamesForOneHomeAreKeptAsTheRealOne() throws {
        for homes in [["/home/new", "/home/old"], ["/home/old", "/home/new"]] {
            let probe = try Self.answered {
                $0["homes"] = homes.map { ["path": $0, "user": "u"] }
                $0["tools"] = Dictionary(uniqueKeysWithValues: homes.map { ($0, ["claude"]) })
                $0["real_homes"] = ["/home/new": "/home/new", "/home/old": "/home/new"]
            }
            #expect(probe.homes == [RemoteHome(path: "/home/new", user: "u")])
            #expect(!probe.homesLeftOut)
            let plan = try SetupPlannerTests.plan(probe)
            #expect(plan.changes.map(\.path) == ["/home/new/.swarmbar/swarmbar-remote-hook.sh"])
        }
        // Two links to a directory that is itself not listed: the first.
        let links = try Self.answered {
            $0["homes"] = [["path": "/home/a", "user": "u"], ["path": "/home/b", "user": "u"]]
            $0["real_homes"] = ["/home/a": "/srv/u", "/home/b": "/srv/u"]
        }
        #expect(links.homes == [RemoteHome(path: "/home/a", user: "u")])
    }

    /// Swift calls two spellings of an accented name equal, and so does
    /// every table keyed by one, though a Linux host can have a directory
    /// of each. What was reported of one cannot be told from the other's, so
    /// neither is used, and the host says so rather than reading Ready.
    @Test func homesThatOnlyDifferInHowTheySpellAnAccentAreLeftOut() throws {
        let composed = "/home/jos\u{E9}", decomposed = "/home/jose\u{301}"
        try #require(composed == decomposed)
        let probe = try Self.answered {
            $0["homes"] = [["path": composed, "user": "a"], ["path": "/home/u", "user": "u"],
                           ["path": decomposed, "user": "b"], ["path": composed, "user": "a"]]
        }
        #expect(probe.homes == [RemoteHome(path: "/home/u", user: "u")])
        #expect(probe.homesLeftOut)
        let real = try Self.answered {
            $0["homes"] = [["path": "/home/a", "user": "a"], ["path": "/home/u", "user": "u"],
                           ["path": "/home/b", "user": "b"]]
            $0["real_homes"] = ["/home/a": composed, "/home/u": "/home/u", "/home/b": decomposed]
        }
        #expect(real.homes == [RemoteHome(path: "/home/u", user: "u")])
        #expect(real.homesLeftOut)
        var user = real
        user.sudoOK = true
        let judged = HostAssessment.assess(user: user, root: real, failure: nil, watchAs: .everyUser)
        #expect(judged.status == .needsSetup([HostAssessment.homesLeftOutReason]))
        #expect(HostAssessment.homesLeftOutReason == "SwarmBar couldn't read every home on this host. Check again.")
        // Watched as one login, another account's home is not looked at in
        // the first place. Its own is, and is missed.
        #expect(HostAssessment.assess(user: real, root: nil, failure: nil, watchAs: .loginUser).status == .ready)
        user.user = "a"
        #expect(HostAssessment.assess(user: user, root: nil, failure: nil, watchAs: .loginUser).status
            == .needsSetup([HostAssessment.homesLeftOutReason]))
    }

    /// The same goes for accounts: one whose name spells an accent in the
    /// other way is somebody else, whose agents are not the login's and
    /// whose home it doesn't set up.
    @MainActor
    @Test func accountsThatOnlyDifferInHowTheySpellAnAccentAreTwo() async throws {
        let login = "jos\u{E9}", other = "jose\u{301}"
        try #require(login == other)
        let probe = try Self.answered {
            $0["user"] = login
            $0["homes"] = [["path": "/home/a", "user": login], ["path": "/home/b", "user": other]]
            $0["tools"] = ["/home/a": ["claude"], "/home/b": ["claude", "opencode"]]
            $0["installed"] = ["/home/a": ["claude"]]
            $0["processes"] = [(login, "codex"), (other, "grok"), (other, "codex")].enumerated().map { index, process in
                ["pid": index + 2, "ppid": 1, "user": process.0, "comm": process.1, "args": "", "cwd": "", "tty": "", "open": [String]()]
            }
        }
        #expect(HostAssessment.assess(user: probe, root: nil, failure: nil, watchAs: nil).suggestedWatchAs == nil)
        let check = RemoteMonitorSupervisor.check((probe, nil, nil), alias: "devbox", watchAs: .loginUser)
        #expect(check.assessment.status == .ready && check.assessment.hiddenSessions == 2)
        #expect(check.tools == [.claudeCode, .codex, .openCode])
        #expect(check.hiddenUsers.map { Array($0.utf8) } == [Array(other.utf8)])
        for plan in [try SetupPlannerTests.plan(probe, watchAs: .loginUser), try SetupPlanner.undoPlan(probe: probe, watchAs: .loginUser)] {
            #expect(!plan.changes.isEmpty && plan.changes.allSatisfy { $0.path.hasPrefix("/home/a/") })
            #expect(probe.homes.map(plan.isLogins) == [true, false])
        }

        let services = FakeWizardServices()
        services.outcomes = ["devbox": [(probe, nil, nil)]]
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        registry.upsert(RemoteHost(alias: "devbox", watchAs: .loginUser))
        let model = RemoteWizardModel(services: services, registry: registry)
        await model.startSetUp(alias: "devbox")
        #expect(model.watchContext(for: "devbox")?.otherSessions == 2)
        #expect(model.watchContext(for: "devbox")?.otherUsers.map { Array($0.utf8) } == [Array(other.utf8)])
        #expect(model.changeGroups(for: "devbox").map(\.title) == ["Claude Code", "Codex"])
        #expect(model.notInTmuxLines(for: "devbox") == ["1 Codex session isn't in tmux: answer it in its terminal"])
    }

    /// Of a home's bridge files only SwarmBar's own three are looked for, so
    /// no more than those are kept, where the host says exactly they are.
    @Test func aHomesBridgeFilesAreTheThreeSwarmBarHas() throws {
        let home = "/home/jos\u{E9}", twin = "/home/jose\u{301}", own = SetupPlanner.bridgePaths(home: "/home/jos\u{E9}")
        #expect(own.count == 3 && own.allSatisfy(SetupPlanner.isBridge))
        let probe = try Self.answered {
            $0["homes"] = [["path": home, "user": "u"], ["path": "/home/v", "user": "v"]]
            $0["bridges"] = [home: (SetupPlanner.bridgePaths(home: twin) + ["\(home)/x"] + own + own).map { ["path": $0, "sha256": "ab"] },
                             "/home/v": [[String: Any]]()]
        }
        #expect(probe.bridges?[home]?.map { Array($0.path.utf8) } == own.map { Array($0.utf8) })
        #expect(probe.bridges?["/home/v"]?.isEmpty == true && probe.bridges?["/home/w"] == nil)
        #expect(probe.homes.count == 2 && !probe.homesLeftOut)
    }

    /// A name past ASCII takes up to a hundred times as long to look up, and
    /// the decoder does it before anything is known of the reply. No host has
    /// two megabytes of them, whether as names in the reply or as the paths,
    /// realpaths and owners of its homes.
    @Test(arguments: ["tables", "escaped", "fields", "homes", "realpaths", "owners"])
    func aReplyThatIsMostlyNamesIsNotUsed(where place: String) throws {
        // Ten letters each, as many homes as an honest reply has room for.
        func reply(_ homes: Int, letters: Int) throws -> Data {
            let name = String(repeating: "\u{4E2D}", count: letters), paths = (0..<homes).map { "/home/\(name)\($0)" }
            let line = try Self.line {
                switch place {
                case "tables", "escaped":
                    $0["homes"] = paths.map { ["path": $0, "user": "u"] }
                    for table in ["tools", "installed", "installed_unknown", "configs", "bridges", "claude_dirs"] {
                        $0[table] = Dictionary(uniqueKeysWithValues: paths.map { ($0, [String]()) })
                    }
                case "fields": for path in paths { $0[path] = 1 }
                case "homes": $0["homes"] = paths.map { ["path": $0, "user": "u"] }
                case "realpaths":
                    $0["homes"] = paths.indices.map { ["path": "/home/\($0)", "user": "u"] }
                    $0["real_homes"] = Dictionary(uniqueKeysWithValues: paths.indices.map { ("/home/\($0)", paths[$0]) })
                default: $0["homes"] = paths.indices.map { ["path": "/home/\($0)", "user": "\(name)\($0)"] }
                }
            }
            guard place == "escaped" else { return line }
            // As python writes them.
            return Data(String(decoding: line, as: UTF8.self).replacing("\u{4E2D}", with: "\\u4e2d").utf8)
        }
        guard case .answered(let probe) = Self.interpret(try reply(2_800, letters: 10)) else {
            Issue.record("an honest host's names were too much")
            return
        }
        #expect(probe.homes.count == (place == "fields" ? 1 : 2_800) && !probe.homesLeftOut)
        let line = try reply(place == "tables" ? 1_300 : place == "escaped" ? 700 : 8_000, letters: 90)
        var said: ProbeRunner.Reply?
        let took = processorSeconds { said = Self.interpret(line) }
        guard case .failed(.other(let why))? = said else {
            Issue.record("a reply of \(line.count) bytes, mostly names, was used")
            return
        }
        #expect(why == "The host's reply couldn't be read" || why.hasSuffix(" bytes of home names is over the limit"), "\(why)")
        #expect(took < 2, "\(took)")
    }

    // MARK: What a host may put on screen

    private static let huge = String(repeating: "x", count: 4 << 20)
    /// One Character, megabytes long.
    private static let stacked = "a" + String(repeating: "\u{301}", count: 1 << 20)

    /// Each is one line of the usual length at most, with nothing hidden in
    /// it. Says only how one that isn't starts: a failure that printed
    /// megabytes would take minutes to report.
    private static func expectShowable(
        _ lines: [String], _ what: String = "", sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let odd = lines.filter { text in
            text.isEmpty || text.unicodeScalars.count > DisplayText.maxScalars || DisplayText.line(text) != text
        }.map { String(String.UnicodeScalarView($0.unicodeScalars.prefix(60))) }
        #expect(odd == [], "\(what)", sourceLocation: sourceLocation)
    }

    /// Every line the pick, the choice in step 3, the done step and the
    /// Hosts tab make of one host's probe.
    @MainActor
    private static func linesShown(for outcome: HostAssessmentInput) async -> [String] {
        let services = FakeWizardServices()
        services.aliases = ["devbox"]
        services.outcomes = ["devbox": [outcome]]
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        let model = RemoteWizardModel(services: services, registry: registry)
        await model.lookForHosts()
        model.watchAs["devbox"] = .loginUser
        var lines: [String] = []
        for row in model.rows {
            if let problem = row.problem { lines.append(problem) }
            switch row.assessment?.status {
            case .cantConnect(let problem)?: lines.append(problem.message)
            case .needsSetup(let reasons)?: lines += reasons + [row.assessment?.summary ?? ""]
            case .ready?: lines.append(row.assessment?.summary ?? "")
            case nil: break
            }
            if let context = model.watchContext(for: row.id) {
                lines += [WizardCopy.othersRunAs(context), WizardCopy.loginLine(context),
                          WizardCopy.hiddenLine(context), WizardCopy.partialLine(context)].compactMap { $0 }
            }
        }
        for watchAs in [WatchAs.loginUser, .everyUser] {
            let check = RemoteMonitorSupervisor.check(outcome, alias: "devbox", watchAs: watchAs)
            for sessions in [0, 3] {
                lines.append(HostRowText.status(
                    host: RemoteHost(alias: "devbox", watchAs: watchAs), reachability: nil, sessions: sessions,
                    assessment: check.assessment, loginUser: check.loginUser, hiddenUsers: check.hiddenUsers))
            }
        }
        return lines
    }

    private static func failure(_ reply: [String: Any]) throws -> HostProblem {
        let line = try JSONSerialization.data(withJSONObject: reply)
        guard case .failed(let problem) = interpret(line) else { throw Refused(reply: interpret(line)) }
        return problem
    }

    /// The host's own words for a failure went to the row whole: megabytes
    /// of them, laid out on the main thread each time Settings, Hosts opened.
    @MainActor
    @Test func aFailureOfMegabytesIsOneShortLineWhereverItIsShown() async throws {
        let tricky = "one\ntwo\r\nthree\u{202E}four\u{1B}[2K"
        for words in [Self.huge, Self.stacked, tricky, tricky + Self.huge] {
            for reply in [["ok": false, "error": words], ["ok": false, "python": "3.6.\(words)", "error": words]] {
                let problem = try Self.failure(reply)
                if case .pythonTooOld(let version?) = problem { Self.expectShowable([version]) }
                let lines = await Self.linesShown(for: (nil, nil, problem))
                let count = lines.count
                #expect(count == 5)
                Self.expectShowable(lines)
            }
        }
        // What an honest helper says still reads as it did.
        #expect(try Self.failure(["ok": false, "error": "probe failed: boom"]) == .other("probe failed: boom"))
        #expect(try Self.failure(["ok": false, "python": "3.6.9", "error": "x"]) == .pythonTooOld("3.6.9"))
        #expect(try Self.failure(["ok": false, "error": " \n"]) == .other("The probe failed on the host"))
        #expect(try Self.failure(["ok": false]) == .other("The probe failed on the host"))
    }

    /// The same words around a reply that is otherwise good.
    @MainActor
    @Test func aGoodReplyWithAnOldPythonOfMegabytesIsOneShortLine() async throws {
        let line = try Self.line { $0["python"] = "3.6." + Self.huge }
        guard case .failed(let problem) = Self.interpret(line) else {
            Issue.record("an old python was taken")
            return
        }
        Self.expectShowable(await Self.linesShown(for: (nil, nil, problem)))
        // An unreadable version is let through, but not at that length.
        Self.expectShowable([try Self.answered { $0["python"] = "next\n" + Self.huge }.python])
    }

    /// The account and the host are matched as well as shown, so a name is
    /// taken as it came or the reply is not used at all, never cut.
    @MainActor
    @Test(arguments: ["user", "hostname", "system"])
    func aNameThatIsNoNameRefusesTheReply(field: String) async throws {
        for name in [Self.huge, Self.stacked, "ro\not", "ro\u{202E}ot", "root\u{0}", String(repeating: "a", count: 301)] {
            let line = try Self.line { $0[field] = name }
            guard case .failed(let problem) = Self.interpret(line) else {
                Issue.record("a \(field) of \(name.utf8.count) bytes was taken")
                continue
            }
            Self.expectShowable(await Self.linesShown(for: (nil, nil, problem)))
        }
        // Names a directory service gives are names.
        for name in ["jos\u{E9}", "EXAMPLE\\dev user", "first.last@corp.example.invalid"] {
            #expect(throws: Never.self) { try Self.answered { $0[field] = name } }
        }
    }

    /// Who runs an agent is shown beside the choice it decides. Any number
    /// of names of any length still make one short line, and one odd name
    /// costs nobody the check.
    @MainActor
    @Test func processOwnersAreShownInOneShortLineHoweverManyOrLong() async throws {
        func process(_ pid: Int, _ user: String) -> [String: Any] {
            ["pid": pid, "ppid": 1, "user": user, "comm": "codex", "args": "codex resume", "cwd": "/home/x",
             "tty": "pts/1", "open": ["/home/x/a"], "screen": "secret"]
        }
        let odd = try Self.answered {
            $0["processes"] = [process(1, "u"), process(2, Self.huge), process(3, "a\nb"), process(4, Self.stacked)]
        }
        Self.expectShowable(odd.processes.map(\.user))
        // One that is no account's name is called what a row calls it.
        #expect(odd.processes.map(\.user) == ["u"] + Array(repeating: RemoteHome.unnamedOwner, count: 3))
        Self.expectShowable(await Self.linesShown(for: (odd, nil, nil)))
        // Nothing here reads a process's arguments, folder or files.
        let bare = odd.processes.allSatisfy { $0.args.isEmpty && $0.cwd.isEmpty && $0.open.isEmpty && $0.screen == nil }
        #expect(bare)

        let one = try Self.answered { $0["processes"] = [process(2, Self.huge)] }
        Self.expectShowable(await Self.linesShown(for: (one, nil, nil)))
        let many = try Self.answered { $0["processes"] = (1...20_000).map { process($0, "account-number-\($0)") } }
        Self.expectShowable(await Self.linesShown(for: (many, nil, nil)))
    }

    @Test func warningsAreShortLinesToo() throws {
        let probe = try Self.answered { $0["warnings"] = [Self.huge, "a\nb\u{202E}", "home /home/v not looked at: OSError"] }
        Self.expectShowable(probe.warnings)
        #expect(probe.warnings.last == "home /home/v not looked at: OSError")
    }

    /// A path or a hash goes into a plan, its shell lines and a write, so
    /// one past any real length is refused, not cut. A home's owner names
    /// the folders in it, so that costs their home and no other, and the
    /// host says a home could not be read rather than reading Ready.
    @Test func aPathOrHashThatIsNoneCostsOnlyItsOwnHome() throws {
        let long = "/home/v/" + String(repeating: "d/", count: 2_000) + "settings.json"
        let hash = String(repeating: "e", count: 64)
        func config(_ path: String, _ sha: String) -> [String: Any] { ["tool": "claude", "path": path, "sha256": sha, "text": "{}\n"] }
        let usual = "/home/v/.claude/settings.json"
        let spoiled: [(String, (inout [String: Any]) -> Void)] = [
            ("config path", { $0["configs"] = ["/home/v": [config(long, hash)]] }),
            // Short enough, but looking it up costs the square of the run.
            ("config path of marks", { $0["configs"] = ["/home/v": [config("/home/v/a\(HostileText.marks(101))/settings.json", hash)]] }),
            ("profile path of marks", { $0["claude_dirs"] = ["/home/v": [["path": "/home/v/a\(HostileText.marks(101))", "settings": "missing"]]] }),
            ("config hash", { $0["configs"] = ["/home/v": [config(usual, hash + "e")]] }),
            ("config hash in shell", { $0["configs"] = ["/home/v": [config(usual, "'; id; '")]] }),
            ("bridge path", { $0["bridges"] = ["/home/v": [["path": long, "sha256": hash]]] }),
            ("bridge hash", { $0["bridges"] = ["/home/v": [["path": usual, "sha256": Self.huge]]] }),
            ("profile path", { $0["claude_dirs"] = ["/home/v": [["path": long, "settings": "missing"]]] }),
            ("realpath", { $0["real_homes"] = ["/home/v": long] }),
            ("owner", { $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "/home/v", "user": "v\nroot"]] }),
            ("home path", { $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "/home/\u{202E}v", "user": "v"]] }),
            ("home path length", { $0["homes"] = [["path": "/home/u", "user": "u"], ["path": long, "user": "v"]] }),
            ("home path not absolute", { $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "home/v", "user": "v"]] }),
        ]
        for (what, spoil) in spoiled {
            let probe = try Self.answered {
                $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "/home/v", "user": "v"]]
                $0["tools"] = ["/home/u": ["claude"], "/home/v": ["claude"]]
                spoil(&$0)
            }
            #expect(probe.homes == [RemoteHome(path: "/home/u", user: "u")], "\(what)")
            #expect(probe.homesLeftOut, "\(what)")
            let judged = HostAssessment.assess(user: probe, root: probe, failure: nil, watchAs: .everyUser, helperSHA256: nil)
            guard case .needsSetup(let reasons) = judged.status else {
                Issue.record("\(what) read as \(judged.status)")
                continue
            }
            #expect(reasons.contains(HostAssessment.homesLeftOutReason), "\(what)")
            // The home beside it is still planned, and nothing names the other.
            let plan = try SetupPlannerTests.plan(probe)
            #expect(!plan.changes.isEmpty, "\(what)")
            #expect(plan.changes.allSatisfy { $0.path.hasPrefix("/home/u/") }, "\(what)")
        }
        // Any path up to the limit is used, far longer than a real one.
        let edge = "/home/u/" + String(repeating: "d", count: ProbeResult.maxPathBytes - 8)
        #expect(try !Self.answered { $0["configs"] = ["/home/u": [config(edge, hash)]] }.homesLeftOut)
        #expect(try Self.answered { $0["configs"] = ["/home/u": [config(edge + "d", hash)]] }.homesLeftOut)
        // An installed helper reported so is one that was not reported, and
        // a hash that is none says nothing, never that it is current.
        let helpers = try Self.answered {
            $0["self_sha256"] = Self.huge
            $0["helper"] = [["path": long, "sha256": hash], ["path": HelperLaunch.rootHelperPath, "sha256": "'; id; '"],
                            ["path": "/home/u/.swarmbar/swarmbar-helper", "sha256": hash]]
        }
        #expect(helpers.selfSHA256 == nil)
        #expect(helpers.helper == [.init(path: "/home/u/.swarmbar/swarmbar-helper", sha256: hash)])
    }

    /// What the helper says of a change, and of removing a host, is drawn
    /// as well.
    @MainActor
    @Test func whatTheHelperSaysIsOneShortLineToo() throws {
        let long = String(repeating: "x", count: 10_000)
        for words in [Self.huge, Self.stacked, long, "one\ntwo\u{202E}"] {
            let refusal = try JSONSerialization.data(withJSONObject: ["ok": false, "error": words])
            guard case .failed(let step) = SetupApplier.outcome(of: refusal),
                  case .failed(let removal) = RemoteMonitorSupervisor.cleanup(from: refusal)
            else {
                Issue.record("a refusal was not reported")
                continue
            }
            Self.expectShowable([step, removal])
        }
        for words in [long, "a" + String(repeating: "\u{301}", count: 4_000), "one\ntwo\u{202E}"] {
            let kept = try JSONSerialization.data(withJSONObject: [
                "ok": true, "shared": false, "kept": Array(repeating: ["path": words, "reason": words], count: 40),
            ])
            let cleanup = RemoteMonitorSupervisor.cleanup(from: kept)
            guard case .cleaned(let paths, rootUnknown: false) = cleanup, paths.count == 40 else {
                Issue.record("a cleanup was not reported")
                continue
            }
            Self.expectShowable(paths)
            let note = HostRowText.removalNote(RemoteHost(alias: "devbox"), cleanup, rootFiles: .there).unicodeScalars.count
            #expect(note < 3 * DisplayText.maxScalars)
        }
        #expect(SetupApplier.outcome(of: Data(#"{"ok":false,"error":"not allowed"}"#.utf8)) == .failed("not allowed"))
        // A reply no honest helper sends is not parsed on the main actor.
        let flood = Data(#"{"ok":true,"shared":false,"kept":["#.utf8) + Data(repeating: 0x20, count: 2 << 20) + Data("]}".utf8)
        #expect(RemoteMonitorSupervisor.cleanup(from: flood) == .failed("its reply couldn't be read"))
    }

    @Test func sshsOwnWordsAreNeutralToo() {
        let said = SSHFailure.classify(stderr: "Warning: x\n\u{1B}[31mConnection\u{202E} closed\u{7}\n", exitStatus: 255)
        #expect(said == .other("\u{241B}[31mConnection<U+202E> closed\u{2407}"))
        let fused = SSHFailure.classify(stderr: "a" + String(repeating: "\u{301}", count: 20_000) + "\n", exitStatus: 255)
        Self.expectShowable([fused.message])
    }

    // MARK: What of a config is read

    private static func config(_ tool: String, _ path: String, _ text: String, backup: String? = nil) -> [String: Any] {
        var file: [String: Any] = ["tool": tool, "path": path, "sha256": SetupPlannerTests.sha(text), "text": text]
        if let backup { file["backup_text"] = backup }
        return file
    }

    private static func homes(_ paths: [String]) -> [[String: Any]] {
        paths.map { ["path": $0, "user": String($0.split(separator: "/").last!)] }
    }

    /// The helper sends no more of a config than this, and says of a longer
    /// one that it did not read it. One that comes all the same is taken for
    /// that, and costs nothing but itself.
    @Test func aConfigLongerThanTheHelperSendsIsNotRead() throws {
        func json(_ bytes: Int) -> String { "{\"x\": \"" + String(repeating: "a", count: bytes - 9) + "\"}" }
        let most = json(JSONText.maxBytes), longer = json(JSONText.maxBytes + 1)
        let settings = "/home/v/.claude/settings.json", openCode = "/home/v/.config/opencode/opencode.json"
        let probe = try Self.answered {
            $0["homes"] = Self.homes(["/home/u", "/home/v"])
            $0["tools"] = ["/home/u": ["claude"], "/home/v": ["claude", "opencode"]]
            $0["installed"] = ["/home/v": ["claude"]]
            $0["configs"] = ["/home/u": [Self.config("claude", "/home/u/.claude/settings.json", most, backup: most)],
                             "/home/v": [Self.config("claude", settings, longer, backup: most),
                                         Self.config("opencode", openCode, most, backup: longer)]]
        }
        #expect(probe.homes.count == 2 && !probe.homesLeftOut)
        let u = try #require(probe.configs["/home/u"]?.first), v = try #require(probe.configs["/home/v"])
        #expect(u.text == most && u.backupText == most && u.backupUnreadable == nil)
        #expect(v.map { $0.text == nil } == [true, false] && v.map { $0.backupText == nil } == [false, true])
        // There is a backup, and it was not read, which is not the same as none.
        #expect(v.map(\.backupUnreadable) == [nil, true])
        #expect(v.map(\.sha256) == [SetupPlannerTests.sha(longer), SetupPlannerTests.sha(most)])

        let plan = try SetupPlannerTests.plan(probe), undo = try SetupPlanner.undoPlan(probe: probe, watchAs: .everyUser)
        for change in [plan, undo].map({ SetupPlannerTests.change($0, at: settings) }) {
            #expect(change?.action == .byHand)
            #expect(change?.description.hasPrefix("Edit by hand: SwarmBar couldn't read \(settings). ") == true)
        }
        #expect(plan.changes.filter(\.isSent).map(\.path).contains("/home/u/.claude/settings.json"))
        #expect(plan.changes.filter(\.isSent).map(\.path).contains(openCode))
    }

    /// The helper calls Claude Code set up only where every profile has the
    /// hooks. Beside one that has none, a config that it read and whose text
    /// it did not send, or this Mac left out, was passed over by an undo: the
    /// script went, the config still ran it, and SwarmBar said that its
    /// changes were removed.
    @MainActor
    @Test(arguments: ["nothing", "marks", "length", "no text"])
    func anUndoNamesAClaudeConfigItHasNotReadWhileTheScriptIsThere(odd: String) async throws {
        let home = "/home/u", script = SetupPlanner.claudeScript(home: "/home/u"), settings = "/home/u/.claude/settings.json"
        let hooked = try ClaudeHookTransform.install(
            "{\"env\": {\"A\": \"a\(odd == "marks" ? HostileText.marks(101) : "")\"}}", scriptPath: script, family: .remote)
            + String(repeating: " ", count: odd == "length" ? JSONText.maxBytes : 0)
        func outcome(hasScript: Bool) throws -> HostAssessmentInput {
            (try Self.answered {
                var config = Self.config("claude", settings, hooked)
                if odd == "no text" { config["text"] = NSNull() }
                $0["installed"] = [home: [String]()]
                $0["configs"] = [home: [config, Self.config("claude", "/home/u/.claude-b/settings.json", "{}\n")]]
                $0["bridges"] = [home: [["path": script, "sha256": hasScript ? "ab" : NSNull()]]]
            }, nil, nil)
        }
        let probe = try #require(outcome(hasScript: true).user)
        #expect(probe.configs[home]?.map { $0.text != nil } == [odd == "nothing", true])
        let undo = try SetupPlanner.undoPlan(probe: probe, watchAs: .loginUser)
        guard odd != "nothing" else {
            #expect(undo.changes.map(\.path) == [settings, script] && undo.changes.allSatisfy(\.isSent))
            return
        }
        #expect(undo.changes.map(\.action) == [.byHand])
        #expect(undo.changes.map(\.description) == ["Edit by hand: SwarmBar couldn't read \(settings). "
            + "Remove the hooks that run \(script). Then delete \(script)."])

        // The host is not called undone over it until the script is gone.
        let services = FakeWizardServices()
        services.outcomes = ["devbox": [try outcome(hasScript: true), try outcome(hasScript: true), try outcome(hasScript: false)]]
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        registry.upsert(RemoteHost(alias: "devbox", watchAs: .loginUser))
        let model = RemoteWizardModel(services: services, registry: registry)
        await model.startUndo(alias: "devbox")
        #expect(!model.isUndone("devbox"))
        await model.confirmPastedOrRan()
        #expect(!model.isUndone("devbox") && model.handEdits(for: "devbox") == undo.changes.map(\.description))
        await model.confirmPastedOrRan()
        #expect(model.isUndone("devbox") && model.step == .done)
    }

    /// The other tools have one config each, or one that decides, so there
    /// the helper's word is enough: Kimi's own, too long to send, runs
    /// nothing of SwarmBar's, and holds up no undo of BearCode's hooks.
    @Test func anUndoTakesTheHelpersWordForAToolWithOneConfig() throws {
        let home = "/home/u", script = SetupPlanner.kimiScript(home: "/home/u"), bear = "/home/u/.bearcode/config.toml"
        let probe = try Self.answered {
            var kimi = Self.config("kimi", "/home/u/.kimi-code/config.toml", "a = 1\n")
            kimi["text"] = NSNull()
            $0["tools"] = [home: ["kimi", "bearcode"]]
            $0["installed"] = [home: ["bearcode"]]
            $0["configs"] = [home: [kimi, Self.config("bearcode", bear, TomlHooksTransform.install("a = 1\n", scriptPath: script, family: .remote))]]
            $0["bridges"] = [home: [["path": script, "sha256": "ab"]]]
        }
        let undo = try SetupPlanner.undoPlan(probe: probe, watchAs: .loginUser)
        #expect(undo.changes.map(\.path) == [bear, script] && undo.changes.allSatisfy(\.isSent))
    }

    /// A number that is read and can't be written back ended the app at each
    /// plan for the host, for as long as one account there had it in its
    /// settings. It costs that account a hand edit.
    @Test func aNumberThatCantBeWrittenBackCostsOnlyItsOwnConfig() throws {
        try #require(JSONText("{\"a\": -1e400}") == nil)
        let homes = ["/home/u", "/home/v"], claude = homes.map { "\($0)/.claude/settings.json" }
        let openCode = homes.map { "\($0)/.config/opencode/opencode.json" }
        func made(_ change: (Int, String) throws -> String) throws -> ProbeResult {
            var configs: [String: Any] = [:]
            for (index, home) in homes.enumerated() {
                let before = index == 0 ? "{\"a\": -1e400}\n" : "{\"a\": 1}\n"
                let hooks = try change(index, before)
                let plugins = try OpenCodeConfigTransform.install(
                    "{\"a\": 1}\n", pluginSpec: SetupPlanner.pluginSpec(home: home), family: .remote)
                configs[home] = [Self.config("claude", claude[index], hooks, backup: before),
                                 Self.config("opencode", openCode[index], plugins, backup: before)]
            }
            return try Self.answered {
                $0["homes"] = Self.homes(homes)
                $0["tools"] = ["/home/u": ["claude", "opencode"], "/home/v": ["claude", "opencode"]]
                $0["installed"] = $0["tools"]
                $0["configs"] = configs
            }
        }
        let plan = try SetupPlannerTests.plan(made { _, before in before })
        let undo = try SetupPlanner.undoPlan(probe: made { index, before in
            let hooked = try ClaudeHookTransform.install(
                "{\"a\": 1}\n", scriptPath: SetupPlanner.claudeScript(home: homes[index]), family: .remote)
            return index == 0 ? hooked.replacing("\"a\" : 1", with: "\"a\" : -1e400") : hooked
        }, watchAs: .everyUser)
        for made in [plan, undo] {
            let change = SetupPlannerTests.change(made, at: claude[0])
            #expect(change?.action == .byHand)
            #expect(change?.description.hasPrefix("Edit by hand: \(claude[0]) isn't JSON that SwarmBar can edit. ") == true)
            #expect(SetupPlannerTests.change(made, at: claude[1])?.isSent == true)
        }
        #expect(openCode.allSatisfy { SetupPlannerTests.change(undo, at: $0)?.isSent == true })
    }

    /// Settings as people have them, a few KB written over many lines.
    private static func usual(_ rules: Int) -> String {
        let allow = (0..<rules).map { "      \"Bash(npm run test:\($0) --workspace packages/thing)\"" }.joined(separator: ",\n")
        return "{\n  \"env\": { \"EDITOR\": \"vi\", \"PAGER\": \"less\" },\n  \"permissions\": {\n    \"allow\": [\n\(allow)\n"
            + "    ],\n    \"deny\": []\n  },\n  \"model\": \"m\"\n}\n"
    }

    /// One account can fill its home with configs that take longer to go
    /// through than all that a plan may. It goes through so much and no more,
    /// from the homes with the least to read, so that home goes without the
    /// rest of its own, the plan says so, and no other goes without anything.
    @Test func aHomeWithTooMuchToReadGoesWithoutItAlone() throws {
        let short = HostileText.object((0..<19_000).map { String($0, radix: 36) })
        try #require(short.utf8.count <= JSONText.maxBytes)
        let honest = (0..<40).map { "/home/u\($0)" }
        let probe = try Self.answered {
            $0["homes"] = Self.homes(["/home/a"] + honest)
            $0["tools"] = Dictionary(uniqueKeysWithValues: (["/home/a"] + honest).map { ($0, ["claude"]) })
            var configs = Dictionary(uniqueKeysWithValues: honest.map { home in
                (home, [Self.config("claude", "\(home)/.claude/settings.json", Self.usual(40), backup: Self.usual(39))])
            })
            configs["/home/a"] = (0..<14).map { Self.config("claude", "/home/a/.claude-\($0)/settings.json", short) }
            $0["configs"] = configs
        }
        #expect(probe.homes.count == 41 && !probe.homesLeftOut)
        for home in honest {
            let file = try #require(probe.configs[home]?.first)
            #expect(file.text != nil && file.backupText != nil && file.backupUnreadable == nil, "\(home)")
        }
        let read = try #require(probe.configs["/home/a"]).filter { $0.text != nil }.count
        #expect((1..<14).contains(read))
        #expect(probe.configs["/home/a"]?.count == 14 && probe.configs["/home/a"]?.allSatisfy { $0.sha256 != nil } == true)

        let plan = try SetupPlannerTests.plan(probe)
        #expect(!plan.homesLeftOut)
        #expect(honest.allSatisfy { home in SetupPlannerTests.change(plan, at: "\(home)/.claude/settings.json")?.isSent == true })
        let theirs = plan.changes.filter { $0.path.hasPrefix("/home/a/.claude-") }
        #expect(theirs.filter(\.isSent).count == read && theirs.filter { $0.action == .byHand }.count == 14 - read)
    }

    /// Homes with as much to read as each other are gone through as listed.
    /// Put in order by what they are called, long names took longer than all
    /// of their texts.
    @Test func ofHomesWithAsMuchToReadTheFirstListedIsRead() throws {
        for paths in [["/home/b", "/home/a", "/home/c"], ["/home/c", "/home/b", "/home/a"]] {
            var probe = SetupPlannerTests.probe(homes: [:])
            probe.homes = paths.map { RemoteHome(path: $0, user: "u") }
            func read(_ texts: [String]) throws -> [Bool] {
                for (home, text) in zip(paths, texts) {
                    probe.configs[home] = [SetupPlannerTests.config("claude", "\(home)/.claude/settings.json", text)]
                }
                // A line counts for eight bytes, so this is room for five.
                let usable = try probe.usable(within: .init(records: 100, textBytes: 40))
                return paths.map { usable.configs[$0]?.first?.text != nil }
            }
            #expect(try read(["\n\n", "\n\n", "\n\n"]) == [true, true, false])
            // One with less to read still goes before them.
            #expect(try read(["\n\n", "\n\n", "\n"]) == [true, true, true])
            #expect(try read(["\n\n\n", "\n\n\n", "\n\n"]) == [true, false, true])
        }
    }

    /// Configs with nothing odd in them come nowhere near that: one of a few
    /// KB or more counts for at most twice its size, so a host can have
    /// twelve megabytes of them and still have each one read.
    @Test func usualConfigsAreReadUpToHalfTheLimitOfAReply() throws {
        for rules in [30, 400] {
            let text = Self.usual(rules), homes = (0..<20).map { "/home/u\($0)" }
            var probe = SetupPlannerTests.probe(
                homes: Dictionary(uniqueKeysWithValues: homes.map { ($0, String($0.dropFirst(6))) }))
            for home in homes {
                probe.configs[home] = [SetupPlannerTests.config("claude", "\(home)/.claude/settings.json", text, backup: text)]
            }
            let read = try probe.usable(within: .init(records: 1_000, textBytes: 2 * 40 * text.utf8.count))
            #expect(read.configs == probe.configs, "\(rules)")
        }
    }

    /// Text that is small and once took seconds or minutes: keys that all
    /// collide, a long line of combining marks, and one that is nested deep.
    @Test(arguments: ["keys", "marks", "nested"])
    func whatAConfigHoldsNeverMakesItCostMoreThanItsSize(shape: String) throws {
        let settings = "/home/u/.claude/settings.json", toml = "/home/u/.kimi-code/config.toml"
        let openCode = "/home/u/.config/opencode/opencode.json"
        func reply(hostile: Bool) throws -> ProbeResult {
            let script = SetupPlanner.claudeScript(home: "/home/u")
            var texts = [settings: "{}\n", toml: "a = 1\n", openCode: "{}\n"], backups = texts
            switch shape {
            case "keys":
                let keys = hostile ? HostileText.keysOfOneHash(5_000) : HostileText.plainKeys(5_000)
                let hooks = "{\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"bash '\(script)' Stop\"}]}]}"
                texts[settings] = "{\"env\": \(HostileText.object(keys)), \"hooks\": \(hooks)}"
                backups[settings] = "{\"env\": \(HostileText.object(keys))}"
                texts[openCode] = "{\"permission\": \(HostileText.object(keys))}"
                backups[openCode] = "{\"permission\": \(HostileText.object(keys.reversed()))}"
            case "marks":
                // With a letter to each, or all of them in one run.
                let marks = HostileText.marks(60_000)
                let lines = hostile ? marks : marks.unicodeScalars.map { String($0) }.joined(separator: "x")
                texts[toml] = "# >>> SwarmBar remote hooks >>>\n# <<< SwarmBar remote hooks <<<\n[\(lines)\n"
            default:
                let around = hostile ? 99 : 3
                let inside = String(repeating: "1,", count: 100_000) + "1"
                texts[settings] = "{\"x\": " + String(repeating: "[", count: around) + inside
                    + String(repeating: "]", count: around) + "}"
            }
            return try Self.answered {
                $0["tools"] = ["/home/u": ["claude", "kimi", "opencode"]]
                $0["installed"] = ["/home/u": ["claude", "kimi", "opencode"]]
                $0["configs"] = ["/home/u": [("claude", settings), ("kimi", toml), ("opencode", openCode)].map { tool, path in
                    Self.config(tool, path, texts[path]!, backup: backups[path])
                }]
            }
        }
        func cost(_ probe: ProbeResult) throws -> (time: TimeInterval, text: Int) {
            var written = 0
            let time = try processorSeconds {
                for plan in [try SetupPlannerTests.plan(probe), try SetupPlanner.undoPlan(probe: probe, watchAs: .everyUser)] {
                    #expect(plan.changes.count >= 3)
                    written += plan.changes.reduce(0) { $0 + (SetupPlannerTests.newText($1)?.utf8.count ?? 0) }
                }
            }
            return (time, written)
        }
        let fair = try cost(reply(hostile: false)), took = try cost(reply(hostile: true))
        #expect(took.time <= fair.time * 2 + 0.2, "\(took.time) against \(fair.time)")
        #expect(took.text <= fair.text * 2 + (8 << 20), "\(took.text) bytes against \(fair.text)")
    }

    /// The few words a reply is compared by, and the names and paths it is
    /// looked up by, are the host's to choose too. A tool "named" 60,000
    /// combining marks took the main actor half a minute to tell from one
    /// that SwarmBar knows.
    @Test(arguments: ["process", "tool", "installed", "config tool", "profile", "table name", "field name", "home", "realpath"])
    func aWordOrNameOfMarksCostsNothing(what: String) throws {
        let long = "c" + HostileText.marks(60_000)
        let line = try Self.line {
            switch what {
            case "process":
                $0["processes"] = [["pid": 7, "ppid": 1, "user": "u", "comm": long, "args": "", "cwd": "", "tty": "", "open": [String]()]]
            case "tool": $0["tools"] = ["/home/u": [long, "claude"]]
            case "installed": $0["installed"] = ["/home/u": [long, "claude"]]
            case "config tool": $0["configs"] = ["/home/u": [Self.config(long, "/home/u/.claude/settings.json", "{}\n")]]
            case "profile":
                $0["claude_dirs"] = ["/home/u": (0..<6).map { ["path": "/home/u/.claude-\($0)", "settings": long] }]
            case "table name": $0["tools"] = ["/home/u": ["claude"], "/home/\(long)": ["claude"]]
            case "field name": $0[long] = 1
            case "home": $0["homes"] = [["path": "/home/u", "user": "u"], ["path": "/home/\(long)", "user": "v"]]
            default:
                $0["homes"] = Self.homes(["/home/u", "/home/v", "/home/w"])
                $0["real_homes"] = ["/home/v": "/home/\(long)", "/home/w": "/home/\(long)"]
            }
        }
        var reply: ProbeRunner.Reply?
        let took = processorSeconds {
            reply = Self.interpret(line)
            guard case .answered(let probe)? = reply else { return }
            _ = HostAssessment.assess(user: probe, root: probe, failure: nil, watchAs: .loginUser)
            _ = try? SetupPlannerTests.plan(probe, watchAs: .loginUser)
            _ = try? SetupPlanner.undoPlan(probe: probe, watchAs: .loginUser)
        }
        #expect(took < 0.4, "\(took)")
        switch reply {
        case .answered(let probe)?:
            #expect(!what.hasSuffix("name"))
            // What it says of the rest of the host still counts.
            #expect(probe.homes == (what == "config tool" || what == "profile" ? [] : [RemoteHome(path: "/home/u", user: "u")]))
            #expect(probe.homesLeftOut == ["config tool", "profile", "home", "realpath"].contains(what))
        case .failed(let problem)?:
            // A name is looked up before anything is known of the reply.
            #expect(what.hasSuffix("name") && problem == .other("The host's reply couldn't be read"))
        case nil: Issue.record("nothing was read")
        }
    }

    /// Only a name costs that, and only a run that no text has. The scan
    /// that looks for one knows where a string ends.
    @Test func otherRepliesAreReadWhateverIsInTheirStrings() throws {
        let marks = HostileText.marks(60_000)
        for text in [marks, "\"\(marks)\": 1", "\\\"\(marks)\\\\\": ", "\\", "\\\\", "\"", "a\\\":"] {
            let probe = try Self.answered { $0["configs"] = ["/home/u": [Self.config("claude", "/home/u/.claude/settings.json", text)]] }
            #expect(probe.homes.count == 1)
            #expect((probe.configs["/home/u"]?.first?.text == nil) == text.hasLongRunOfMarks)
        }
        // A home whose name takes a mark or two to a letter is a home.
        let named = "/home/\u{5E9}\u{5C1}\u{5B0}\u{5DC}"
        let probe = try Self.answered {
            $0["homes"] = [["path": named, "user": "u"]]
            $0["tools"] = [named: ["claude"]]
        }
        #expect(probe.homes.map(\.path) == [named] && probe.tools[named] == ["claude"])
    }

    // MARK: What a reply at the record limit costs

    /// Two lists this long put a reply just inside the record limit.
    private static let half = ProbeResult.Limits.standard.records / 2 - 20

    /// One home listed as often as fits, beside a table entry for it that
    /// is as long: a few megabytes at most, and well inside the limits.
    private static func repeatedHome(_ table: String) throws -> ProbeResult {
        try answered {
            $0["homes"] = Array(repeating: ["path": "/home/u", "user": "u"], count: half)
            if table == "configs" {
                $0["configs"] = ["/home/u": (0..<half).map { index -> [String: Any] in
                    ["tool": "claude", "path": "/home/u/.claude-\(index)/settings.json", "sha256": "ab", "text": "{}\n"]
                }]
            } else {
                $0["tools"] = ["/home/u": Array(repeating: "codex", count: half)]
            }
        }
    }

    /// As many records as `repeatedHome`, from a host with as many homes as
    /// that takes, each listing its own tools or configs.
    private static func manyHomes(_ table: String) throws -> ProbeResult {
        let paths = (0..<(2 * half / 6)).map { "/home/u\($0)" }
        return try answered {
            $0["homes"] = paths.map { ["path": $0, "user": "u"] }
            if table == "configs" {
                $0["tools"] = Dictionary(uniqueKeysWithValues: paths.map { ($0, ["claude"]) })
                $0["configs"] = Dictionary(uniqueKeysWithValues: paths.map { path -> (String, Any) in
                    (path, (0..<2).map { index -> [String: Any] in
                        ["tool": "claude", "path": "\(path)/.claude-\(index)/settings.json", "sha256": "ab", "text": "{}\n"]
                    })
                })
            } else {
                $0["tools"] = Dictionary(uniqueKeysWithValues: paths.map { ($0, Array(repeating: "codex", count: 4)) })
            }
        }
    }

    /// The quickest of three, so a busy machine slows both sides alike.
    private static func quickest(_ work: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<3).map { _ in clock.measure(work) }.min() ?? .zero
    }

    /// All the copies of a home share the one realpath reported for it, and
    /// that is as long as the host likes. Looked up again for each copy, a
    /// reply of 1 MB took minutes to read, and no other host was checked
    /// meanwhile. Against a reply that spends its bytes on homes instead.
    @Test(arguments: [(49_000, 1_000), (49_000, 8_192), (300, 1 << 20)])
    func aRealpathIsLookedUpOnceHoweverOftenItsHomeIsListed(copies: Int, bytes: Int) throws {
        let honest = try Self.line {
            let paths = (0..<20_000).map { "/home/u\($0)" }
            $0["homes"] = paths.map { ["path": $0, "user": "u"] }
            $0["real_homes"] = Dictionary(uniqueKeysWithValues: paths.map { ($0, $0) })
        }
        let hostile = try Self.line {
            $0["homes"] = Array(repeating: ["path": "/home/v", "user": "v"], count: copies)
                + [["path": "/home/u", "user": "u"]]
            $0["real_homes"] = ["/home/v": "/" + String(repeating: "x", count: bytes)]
        }
        let clock = ContinuousClock()
        let fair = clock.measure { _ = Self.interpret(honest) }
        var reply: ProbeRunner.Reply?
        let took = clock.measure { reply = Self.interpret(hostile) }
        #expect(took <= fair + .milliseconds(500), "\(took) against \(fair)")
        // No path is that long, so that home is left out and no other.
        guard case .answered(let probe)? = reply else {
            Issue.record("one home's realpath cost the whole reply")
            return
        }
        #expect(probe.homes == [RemoteHome(path: "/home/u", user: "u")])
        #expect(probe.homesLeftOut)
    }

    /// The reply is the first line that opens with a brace, whatever a login
    /// shell prints around it.
    @Test func theReplyIsFoundAmongWhatTheShellPrints() throws {
        let reply = try Self.line()
        let bare = reply.dropLast()
        for (before, line, after) in [
            ("", reply, ""), ("", bare, ""), ("Welcome\n\n{\n", reply, "bye\n{}\n"), ("  a {b}\r\n", bare, "\r\n"),
            (String(repeating: "a\n", count: 1 << 19), reply, ""), ("", Data("   ".utf8) + bare, "\nx"),
        ] {
            let all = Data(before.utf8) + line + Data(after.utf8)
            let found: Bool = if case .answered = Self.interpret(all) { true } else { false }
            // A brace alone on a line is where the reply was to be, and is
            // no reply.
            #expect(found == !before.contains("\n{"), "\(before.prefix(20).debugDescription)")
        }
        for none in ["", "\n", "\n\n  \n", "no reply\n", " [1]\n"] {
            #expect(Self.interpret(Data(none.utf8)) == .failed(.other("The host's reply couldn't be read")))
        }
    }

    /// Hosts are checked side by side, and one that answers with as much as
    /// it may is only slow for itself.
    @Test func oneHostsLongReplyHoldsUpNoOther() async throws {
        let long = try Self.line {
            $0["processes"] = (1...20_000).map { pid -> [String: Any] in
                ["pid": pid, "ppid": 1, "user": "\(pid)" + String(repeating: "x", count: 300), "comm": "codex",
                 "args": "", "cwd": "", "tty": "", "open": [String]()]
            }
        }
        let short = try Self.line()
        let runner = ProbeRunner(helperSource: Data()) { arguments, _, _ in
            .init(status: 0, stdout: arguments.contains("slow") ? long : short, stderr: Data(), timedOut: false)
        }
        var answered: [String] = []
        for await (alias, outcome) in runner.probeAll(["slow", "a", "b", "c", "d"]) {
            #expect(outcome.user != nil)
            answered.append(alias)
        }
        // Asked first, it is not what the others wait for. Two of them are
        // enough to say so on a machine with few threads to spare.
        #expect(try #require(answered.firstIndex(of: "slow")) >= 2, "\(answered)")
    }

    /// Every table is joined to the list of homes, so a home listed 25,000
    /// times beside 25,000 entries of its own was 600 million steps, each
    /// time a host was assessed, planned, undone or its sheet drawn, all on
    /// the main actor.
    @MainActor
    @Test(arguments: ["tools", "configs"])
    func aRepeatedHomeCostsNoMoreThanAnHonestReplyOfItsSize(table: String) async throws {
        let repeated = try Self.repeatedHome(table), honest = try Self.manyHomes(table)
        // Before anything is timed: unreduced, one run takes many minutes.
        try #require(repeated.homes.count == 1)
        try #require(honest.homes.count == 2 * Self.half / 6)

        func costs(_ probe: ProbeResult) async -> [(name: String, time: Duration)] {
            var costs = [
                ("assess", Self.quickest {
                    _ = HostAssessment.assess(user: probe, root: nil, failure: nil, watchAs: .loginUser)
                }),
                ("plan", Self.quickest { _ = try? SetupPlannerTests.plan(probe, watchAs: .loginUser) }),
                ("undoPlan", Self.quickest { _ = try? SetupPlanner.undoPlan(probe: probe, watchAs: .loginUser) }),
            ]
            // The tools the sheet lists, asked for each time it is drawn.
            let services = FakeWizardServices()
            services.outcomes = ["devbox": [(probe, nil, nil)]]
            let model = RemoteWizardModel(
                services: services, registry: RemoteHostRegistry(defaults: TestPreferences()))
            await model.startSetUp(alias: "devbox")
            costs.append(("changeGroups", Self.quickest { _ = model.changeGroups(for: "devbox") }))
            if table == "tools" { #expect(model.changeGroups(for: "devbox").map(\.title) == ["Codex"]) }
            return costs
        }
        for (hostile, fair) in zip(await costs(repeated), await costs(honest)) {
            #expect(hostile.time <= fair.time * 5 + .milliseconds(500),
                    "\(hostile.name): \(hostile.time) against \(fair.time)")
        }
    }

    // MARK: Names that take long to tell apart

    /// The ways a host's names are compared, looked up or put in order.
    private static let namings = [
        "bridge files", "processes", "accounts", "owners", "homes", "one file", "profiles", "twin profiles", "tools", "commands",
    ]

    /// A reply of a few megabytes at most, a tenth of what is accepted, with
    /// names of some 290 characters. Slow ones are plain by every rule there
    /// is, but one is another with a single accent put together otherwise, or
    /// each letter in them comes apart into three when it is looked up.
    private static func naming(_ what: String, slow: Bool) throws -> Data {
        let rest = String(repeating: slow ? "\u{1F82}" : "x", count: 284)
        let one = "a" + (slow ? "\u{1F82}" : "x") + rest, twin = "a" + (slow ? "\u{3B1}\u{313}\u{300}\u{345}" : "x") + rest
        let apart = String(repeating: slow ? "\u{FB2C}" : "x", count: 285)
        let word = slow ? "c" + String(repeating: "\u{344}", count: 14) : "antigravity"
        let four = ["claude", "kimi", "bearcode", "opencode"]
        func processes(_ count: Int, user: (Int) -> String, command: String = "codex") -> [[String: Any]] {
            (0..<count).map {
                ["pid": $0 + 2, "ppid": 1, "user": user($0), "comm": command, "args": "", "cwd": "", "tty": "", "open": [String]()]
            }
        }
        func settings(_ home: String, _ folder: (Int) -> String) -> [[String: Any]] {
            (0..<250).map { ["tool": "claude", "path": "\(home)/\(folder($0))/settings.json", "sha256": "ab", "text": "{}\n"] }
        }
        return try line {
            switch what {
            case "bridge files":
                let home = "/home/\(one)"
                $0["homes"] = [["path": home, "user": "u"]]
                $0["tools"] = [home: four]
                $0["installed"] = [home: four]
                $0["bridges"] = [home: (0..<4_000).map { ["path": "/home/\(twin)/x\($0)", "sha256": "ab"] }]
            case "processes":
                $0["user"] = one
                $0["homes"] = [["path": "/home/u", "user": one]]
                $0["processes"] = processes(4_000) { _ in twin }
            case "accounts":
                $0["processes"] = processes(4_000) { "\($0 % 2 == 0 ? one : twin)\($0 * 7_919 % 100_003)" }
            case "owners":
                $0["user"] = one
                $0["homes"] = [["path": "/home/u", "user": one]] + (0..<2_000).map { ["path": "/home/v\($0)", "user": twin] }
            case "homes":
                // Each table has something in it, so each home is looked up there.
                let paths = (0..<2_000).map { "/home/\(apart)\($0)" }
                $0["homes"] = paths.map { ["path": $0, "user": "u"] }
                for table in ["tools", "installed", "installed_unknown"] { $0[table] = [paths[0]: ["codex"]] }
                $0["claude_dirs"] = [paths[0]: [["path": "\(paths[0])/.claude", "settings": "present"]]]
                $0["bridges"] = [paths[0]: [["path": SetupPlanner.claudeScript(home: paths[0])]]]
                $0["configs"] = [paths[0]: [config("claude", "\(paths[0])/.claude/settings.json", "{}\n")]]
                $0["real_homes"] = [paths[0]: paths[0]]
            case "one file":
                // One and the same, so that it is asked whose it is.
                let paths = (0..<1_000).map { "/home/\($0 % 2 == 0 ? one : twin)\($0)" }
                $0["homes"] = paths.map { ["path": $0, "user": "u"] }
                $0["configs"] = Dictionary(uniqueKeysWithValues: paths.map {
                    ($0, [["tool": "claude", "path": "/x", "sha256": "ab", "dev": 1, "ino": 1] as [String: Any]])
                })
            case "profiles", "twin profiles":
                let homes = (0..<16).map { what == "profiles" ? "/home/u\($0)" : "/home/\(one)\($0)" }
                $0["homes"] = homes.map { ["path": $0, "user": "u"] }
                $0["tools"] = Dictionary(uniqueKeysWithValues: homes.map { ($0, ["claude"]) })
                $0["configs"] = Dictionary(uniqueKeysWithValues: homes.enumerated().map { index, home in
                    (home, what == "profiles" ? settings(home) { ".claude-\($0)\(apart)" } : settings("/home/\(twin)\(index)") { ".claude-\($0)" })
                })
            case "tools":
                $0["tools"] = ["/home/u": Array(repeating: word, count: 8_000) + four]
                $0["installed"] = ["/home/u": Array(repeating: word, count: 8_000)]
            default:
                $0["processes"] = processes(24_000, user: { _ in "u" }, command: word)
            }
        }
    }

    /// Two names are one to Swift when they read the same, and to tell it
    /// works through all of both, at each comparison and each look into a
    /// table. A host chooses its names. A few megabytes of them, no longer
    /// than any may be, kept the main actor busy for forty seconds when
    /// Settings, Hosts was opened, and the thread that reads a reply for ten.
    @MainActor
    @Test(arguments: namings)
    func aNameCostsWhatItsLengthDoesHoweverItIsSpelled(what: String) async throws {
        func costs(slow: Bool) async throws -> [(name: String, time: TimeInterval)] {
            let line = try Self.naming(what, slow: slow)
            var reply: ProbeRunner.Reply?
            var costs = [("reading it", processorSeconds { reply = Self.interpret(line) })]
            guard case .answered(let probe)? = reply else { throw Refused(reply: reply ?? .failed(.timedOut)) }
            let services = FakeWizardServices()
            services.outcomes = ["devbox": [(probe, probe, nil)]]
            for watchAs in [WatchAs.loginUser, .everyUser] {
                costs.append(("Settings, \(watchAs)", processorSeconds {
                    _ = RemoteMonitorSupervisor.check((probe, probe, nil), alias: "devbox", watchAs: watchAs)
                }))
                costs.append(("a plan, \(watchAs)", try processorSeconds {
                    let plan = try SetupPlannerTests.plan(probe, watchAs: watchAs)
                    _ = SetupCommand.command(plan: plan, system: "Linux", version: "1", helperSHA256: "")
                    _ = SetupCommand.prompt(plan: plan, hostName: "devbox")
                }))
                costs.append(("an undo, \(watchAs)", try processorSeconds {
                    let plan = try SetupPlanner.undoPlan(probe: probe, watchAs: watchAs)
                    _ = SetupCommand.command(plan: plan, system: "Linux", version: "1", helperSHA256: "")
                    _ = SetupCommand.prompt(plan: plan, hostName: "devbox")
                }))
                let registry = RemoteHostRegistry(defaults: TestPreferences())
                registry.upsert(RemoteHost(alias: "devbox", watchAs: watchAs))
                let model = RemoteWizardModel(services: services, registry: registry)
                await model.startSetUp(alias: "devbox")
                costs.append(("a draw, \(watchAs)", processorSeconds {
                    _ = model.changeGroups(for: "devbox")
                    _ = model.changeGroups(for: "devbox", forCommand: true)
                    _ = model.notInTmuxLines(for: "devbox")
                    _ = model.pasteNotices(for: "devbox")
                }))
            }
            return costs
        }
        for (slow, fair) in zip(try await costs(slow: true), try await costs(slow: false)) {
            // Reading it looks each home's name up as Swift does, a few times.
            let allowance = slow.name == "reading it" ? 0.5 : 0.1
            #expect(slow.time <= fair.time * 3 + allowance, "\(slow.name): \(slow.time) s against \(fair.time) s")
        }
    }
}
