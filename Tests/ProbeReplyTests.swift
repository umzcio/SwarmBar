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
        let judged = HostAssessment.assess(user: real, root: nil, failure: nil, watchAs: .loginUser)
        #expect(judged.status == .needsSetup([HostAssessment.homesLeftOutReason]))
        #expect(HostAssessment.homesLeftOutReason == "SwarmBar couldn't read every home on this host. Check again.")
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
                services: services, registry: RemoteHostRegistry(defaults: UserDefaults(suiteName: "test-\(UUID())")!))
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
}
