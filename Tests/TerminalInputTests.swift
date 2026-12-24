import Darwin
import Foundation
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// A terminal's processes, made up, as the kernel would describe them.
enum MadeTerminal {
    static let device = "/dev/ttys002"

    /// Left out, one leads its own group, the newest on the terminal is in
    /// front, and it reads the terminal and prints to it. An `input` of ""
    /// cannot be told, and `open` adds to what it holds, with nil for closed.
    struct Process {
        var pid: Int
        var args: String
        var parent = 610
        var group: Int?
        var foreground: Int?
        var state = TerminalInput.Row.State.running
        var uid = getuid()
        var started: TimeInterval?
        var input: String?
        var open: [Int32: TerminalInput.Descriptor?] = [:]
        var terminal: String? = MadeTerminal.device
        var command: String?
        var file: String?
        var isReadable = true
    }

    /// The table with the shell all of them were started from.
    static func kernel(_ made: [Process]) -> TerminalInput.Kernel {
        let all = [Process(pid: 610, args: "-bash", parent: 500)] + made
        let newest = all.filter { $0.terminal == device }.max { $0.pid < $1.pid }
        var rows: [Int: TerminalInput.Row] = [:], held: [Int: [Int32: TerminalInput.Descriptor]] = [:]
        for each in all {
            let command = each.command ?? each.args.split(separator: " ").first.map(String.init) ?? ""
            rows[each.pid] = TerminalInput.Row(
                pid: each.pid, parent: each.parent, uid: each.uid, group: each.group ?? each.pid,
                foreground: each.foreground ?? (each.terminal == nil ? -1 : newest.map { $0.group ?? $0.pid } ?? -1),
                state: each.state, startedAt: each.started.map(Date.init(timeIntervalSince1970:)),
                arguments: each.isReadable ? each.args.split(separator: " ").map(String.init) : nil,
                commandName: (command as NSString).lastPathComponent, file: each.file ?? command)
            let output = TerminalInput.Descriptor(path: each.terminal ?? "/dev/null")
            var mine: [Int32: TerminalInput.Descriptor] = [1: output, 2: output]
            if each.input != "" { mine[0] = TerminalInput.Descriptor(path: each.input ?? output.path) }
            for (number, what) in each.open { mine[number] = what }
            held[each.pid] = each.isReadable ? mine : nil
        }
        let onTerminal = all.filter { $0.terminal == device }.compactMap { rows[$0.pid] }
        return TerminalInput.Kernel(
            onTerminal: { [onTerminal] in $0 == device ? onTerminal : nil }, process: { [rows] in rows[$0] },
            descriptors: { [held] in held[$0] })
    }
}

/// What is typed at a terminal goes to whatever reads it, and two agents can
/// live on one: one suspended with another started after it, or one started
/// by the other. A row's answer then reached the other's prompt, whose
/// command nobody had looked at, and a reply to a suspended agent was run by
/// the shell. These are the cases the helper's check of a pane is held to
/// (PaneInputTests in test-swarmbar-helper.py), and the answers are the same.
struct TerminalInputTests {
    private typealias Held = TerminalInput.Descriptor
    private typealias Made = MadeTerminal.Process

    private static let device = MadeTerminal.device

    /// Whether what is typed goes to `pid`, by default the agent the test is
    /// about.
    private static func takes(_ made: [Made], _ pid: Int = 700, _ tool: AgentTool = .codex) -> Bool {
        TerminalInput.goes(to: pid, of: tool, at: device, kernel: MadeTerminal.kernel(made))
    }

    private func takes(_ made: [Made], _ pid: Int = 700, _ tool: AgentTool = .codex) -> Bool {
        Self.takes(made, pid, tool)
    }

    private func one(
        _ pid: Int, _ args: String, from parent: Int = 610, group: Int? = nil, front: Int? = nil,
        state: TerminalInput.Row.State = .running, started: TimeInterval? = nil, input: String? = nil,
        open: [Int32: Held?] = [:]
    ) -> Made {
        Made(pid: pid, args: args, parent: parent, group: group, foreground: front, state: state,
             started: started, input: input, open: open)
    }

    private static func tool(_ args: String) -> AgentTool {
        let program = (String(args.split(separator: " ")[0]) as NSString).lastPathComponent
        return ProbeResult.tool(forProcess: program)!
    }

    // MARK: - In front, and running

    @Test func theOnlyAgentInFrontTakesWhatIsTyped() {
        #expect(takes([one(700, "codex")]))
        #expect(takes([one(700, "/opt/x/bin/codex resume")]))
        // With the servers it runs, which share its group and terminal.
        #expect(takes([
            one(700, "codex", front: 700),
            one(710, "node npm exec some-mcp-server", from: 700, group: 700, front: 700, input: "socket:1"),
            one(711, "node /x/.bin/some-mcp-server claude", from: 710, group: 700, front: 700, input: "socket:1"),
        ]))
        // Not under another tool's name, or for a process that is not there.
        #expect(!takes([one(700, "codex")], 700, .claudeCode))
        #expect(!takes([one(700, "codex")], 701))
        #expect(!takes([one(700, "vim")]))
    }

    @Test func anAgentSuspendedBehindAnotherNeitherTakesKeys() {
        let two = [one(700, "codex", state: .stopped), one(710, "claude")]
        #expect(!takes(two, 700, .codex))
        #expect(!takes(two, 710, .claudeCode))
        // Two of the same tool are two agents as well.
        let same = [one(700, "codex", state: .stopped), one(710, "codex")]
        #expect(!takes(same, 700) && !takes(same, 710))
    }

    @Test func aStoppedAgentTakesNoKeys() {
        #expect(!takes([one(700, "codex", front: 610, state: .stopped)]))
        // Its group may still be the terminal's, as after a kill -STOP.
        #expect(!takes([one(700, "codex", state: .stopped)]))
        #expect(!takes([one(700, "codex", state: .ended)]))
    }

    @Test func anAgentInTheBackgroundTakesNoKeys() {
        // The shell has the terminal, and would run what is typed.
        #expect(!takes([one(700, "codex", front: 610)]))
        #expect(!takes([one(700, "codex", front: -1)]))
        #expect(!takes([one(700, "codex", group: 0, front: 0)]))
    }

    @Test func anotherUsersAgentTakesNoKeys() {
        var other = one(700, "codex")
        other.uid = getuid() + 1
        #expect(!takes([other]))
    }

    // MARK: - Alone

    @Test func anAgentStartedByAnotherNeitherTakesKeys() {
        // In front together: the foreground test alone passes both.
        let nested = [one(700, "claude", front: 700), one(710, "codex", from: 700, group: 700, front: 700)]
        #expect(!takes(nested, 700, .claudeCode))
        #expect(!takes(nested, 710, .codex))
        // Started through something else, or by an agent of the same tool
        // that had been running a while.
        let through = [
            one(700, "claude", front: 700), one(705, "sh -c codex", from: 700, group: 700, front: 700),
            one(710, "codex", from: 705, group: 700, front: 700),
        ]
        #expect(!takes(through, 700, .claudeCode))
        #expect(!takes(through, 710, .codex))
        // Started by its program's own path, which is named for its version.
        let version = [one(700, "codex", front: 700), one(710, "/x/claude/versions/2.1.233", from: 700, group: 700, front: 700)]
        #expect(!takes(version, 700, .codex))
        #expect(!takes(version, 710, .claudeCode))
        // Which says no less of what it is there for.
        for (asked, expected) in [("mcp serve", true), ("--model opus -p tidy", true), ("--agent-id a", false)] {
            let made = [one(700, "codex", front: 700),
                        one(710, "/x/claude/versions/2.1.233 " + asked, from: 700, group: 700, front: 700, input: "pipe:12")]
            #expect(takes(made, 700) == expected, "\(asked)")
        }
        let late = [
            one(700, "claude", front: 700, started: 1000),
            one(710, "claude", from: 700, group: 700, front: 700, started: 1100),
        ]
        #expect(!takes(late, 700, .claudeCode) && !takes(late, 710, .claudeCode))
    }

    @Test func aLauncherAndTheAgentItStartsAreOne() {
        // A launcher goes by its tool's name too, and starts the real
        // program as soon as it runs itself.
        func two(
            _ began: TimeInterval?, _ followed: TimeInterval?, from parent: Int = 700, group: Int = 700
        ) -> [Made] {
            [one(700, "/usr/local/bin/codex", front: group, started: began),
             one(710, "codex", from: parent, group: group, front: group, started: followed)]
        }
        #expect(takes(two(1000, 1000.4), 700) && takes(two(1000, 1000.4), 710))
        // Proved, not assumed: when they started must be known, one must be
        // the other's own child, and both in one group.
        for (began, followed) in [(nil, nil), (1000, nil), (nil, 1000), (1010, 1000)] as [(TimeInterval?, TimeInterval?)] {
            #expect(!takes(two(began, followed), 710), "\(String(describing: began)) \(String(describing: followed))")
        }
        #expect(!takes(two(1000, 1000.4, from: 610), 710))
        #expect(!takes(two(1000, 1000.4, group: 710), 710))
    }

    @Test func aScriptThatStartsAnAgentIsItsLauncherHoweverLongItTakes() {
        // The Mac names a script's process for what runs it, so it is no
        // agent at all. One that gave itself the tool's name is no other: no
        // agent is a shell script.
        for shell in ["/bin/bash", "/bin/sh", "/bin/bash -e", "zsh"] {
            for name in [nil, "codex"] {
                for (began, followed) in [(nil, nil), (1000, 1009), (1000, 9000)] as [(TimeInterval?, TimeInterval?)] {
                    for between in ["", "node /usr/bin/codex resume", "node /usr/bin/npx -y codex", "sh -c codex"] {
                        var script = one(700, shell + " /home/a/bin/codex resume", front: 700, started: began)
                        script.command = name
                        let made = [script]
                            + (between.isEmpty ? [] : [one(705, between, from: 700, group: 700, front: 700)])
                            + [one(710, "codex", from: between.isEmpty ? 700 : 705, group: 700, front: 700, started: followed)]
                        #expect(takes(made, 710), "\(shell) \(between)")
                    }
                }
            }
        }
    }

    @Test func aLauncherThatMayBeAnAgentMustHaveActedLikeOne() {
        // A version manager's shim that stays cannot be told from the agent
        // itself by what it is. So it must have started the other at once,
        // handed its own input on, and gone through nothing but the tool's
        // own scripts.
        func through(_ between: String, _ began: TimeInterval?, _ followed: TimeInterval?) -> [Made] {
            [one(700, "codex", front: 700, started: began), one(705, between, from: 700, group: 700, front: 700),
             one(710, "codex", from: 705, group: 700, front: 700, started: followed)]
        }
        for between in ["node /x/bin/codex.js resume", "/opt/node/bin/node /usr/bin/codex"] {
            #expect(takes(through(between, 1000, 1000.6), 710), "\(between)")
            #expect(!takes(through(between, nil, nil), 710), "\(between)")
            #expect(!takes(through(between, 1000, 1009), 710), "\(between)")
        }
        // How an agent's own tools start something: by a shell's -c, which a
        // model can be talked into within seconds.
        for between in ["sh -c codex", "/bin/bash -lc codex", "bash --norc -c codex", "node -e codex",
                        "node /x/other.js codex", "make codex"] {
            #expect(!takes(through(between, 1000, 1000.6), 700), "\(between)")
            #expect(!takes(through(between, 1000, 1000.6), 710), "\(between)")
        }
        // The same for a child of its own that was given other input and
        // opened the terminal itself. /dev/null is what an agent's tools
        // give whatever they start.
        let keyboard: [Int32: Held?] = [3: Held(path: "/dev/tty")]
        for (outer, inner, expected) in [
            ("pipe:3", "pipe:3", true), ("pipe:3", "pipe:9", false), ("socket:3", "pipe:3", false),
            ("/dev/null", "/dev/null", false), ("", "", false), (Self.device, "pipe:9", false),
        ] {
            let made = [
                one(700, "claude", front: 700, started: 1000, input: outer, open: outer == Self.device ? [:] : keyboard),
                one(710, "claude", from: 700, group: 700, front: 700, started: 1000.6, input: inner, open: keyboard),
            ]
            for pid in [700, 710] { #expect(takes(made, pid, .claudeCode) == expected, "\(outer) \(inner)") }
        }
    }

    // MARK: - Servers

    /// An agent run as another's server: not one a person talks to. Options
    /// of its own may come first, some with a value.
    static let servers = [
        "codex mcp-server", "/opt/x/bin/codex -c model=x app-server --listen y", "codex exec --json -",
        "codex -c a=1 -c b=2 proto", "codex -m gpt-5 mcp-server", "codex --profile work mcp-server",
        "codex -s read-only app-server", "codex --config=model=x mcp-server",
        "codex --search -C /w --add-dir /x -a never exec do things",
        "/home/a/.local/bin/claude mcp serve", "claude -p hello", "claude --debug mcp serve",
        "claude --resume x1 -p hello", "claude --dangerously-skip-permissions --model opus --print",
        "claude --output-format stream-json --input-format stream-json --verbose", "kimi acp",
        "kimi -m k2 --prompt=hello", "opencode serve --port 1", "opencode --log-level debug --print-logs acp",
        "grok agent stdio", "grok -m x --always-approve agent stdio", "grok --cwd /w --single hello",
        "agy --print hello", "agy --model x --sandbox -p hello",
        // As Codex starts the one it keeps in the background.
        "/x/bin/codex app-server --listen unix:// --managed-daemon",
    ]

    /// And what reads like it and is a session with a person in it.
    static let talkedTo = [
        "codex -m gpt-5 fix the exec path", "codex --search fix exec", "codex --profile exec",
        "codex -m gpt-5 resume exec", "codex -- exec", "codex --unheard-of x mcp-server",
        "claude --model opus run mkdir -p x", "claude --continue", "claude --resume x1", "claude --model -",
        "claude --allowedTools Bash(mkdir -p *) Edit", "grok --agent agent", "grok --allow Bash(mkdir -p *)",
        "opencode --model serve", "agy -i explain --print",
    ]

    /// An agent of another tool that starts `args`.
    private static func parent(of args: String) -> (args: String, tool: AgentTool) {
        tool(args) == .claudeCode ? ("codex", .codex) : ("claude", .claudeCode)
    }

    @Test(arguments: servers) func aServerTakesNoKeysItself(args: String) {
        // It can have a session and so a row, and its terminal is that of
        // the agent that started it: the keys would answer that one.
        let (parent, _) = Self.parent(of: args)
        for input in ["pipe:12", "/dev/null", Self.device] {
            #expect(!takes([
                one(700, parent, front: 700), one(710, args, from: 700, group: 700, front: 700, input: input),
            ], 710, Self.tool(args)), "\(input)")
        }
        // Alone in front it is still not a person's: what is pasted would
        // wait for the shell.
        #expect(!takes([one(700, args)], 700, Self.tool(args)))
    }

    @Test(arguments: servers) func aServerChildDoesNotTakeTheKeysAway(args: String) {
        let (parent, tool) = Self.parent(of: args)
        func made(_ input: String, group: Int = 700) -> [Made] {
            [one(700, parent, front: 700), one(710, args, from: 700, group: group, front: 700, input: input)]
        }
        // Its input is a pipe or a socket, so nothing typed reaches it.
        for input in ["pipe:12", "socket:34", "/dev/null"] {
            #expect(takes(made(input), 700, tool), "\(input)")
            // In a group of its own too, as Codex starts its servers.
            #expect(takes(made(input, group: 710), 700, tool), "\(input)")
        }
        // Both are to be proved. A server that reads the terminal could take
        // the keys, and one that cannot be asked might.
        for input in [Self.device, "/dev/tty", "", "/home/a/input"] {
            #expect(!takes(made(input), 700, tool), "\(input)")
        }
        var unread = made("pipe:12")
        unread[1].isReadable = false
        unread[1].command = Self.parent(of: args).args == "codex" ? "claude" : "codex"
        #expect(!takes(unread, 700, tool))
    }

    @Test(arguments: ["codex", "codex resume exec", "claude --resume x", "claude mcp list", "opencode /serve"] + talkedTo)
    func anAgentThatDoesNotSayItIsAServerIsARival(args: String) {
        // Whatever it reads: with its input piped in, a TUI opens the
        // terminal itself.
        let (parent, tool) = Self.parent(of: args)
        #expect(!takes([
            one(700, parent, front: 700), one(710, args, from: 700, group: 700, front: 700, input: "pipe:12"),
        ], 700, tool))
    }

    @Test(arguments: talkedTo) func aSessionIsNotTakenForAServer(args: String) {
        #expect(takes([one(700, args)], 700, Self.tool(args)))
    }

    // MARK: - Reading the terminal

    /// Ways a process with its input piped in can hold the terminal and read
    /// what is typed there: opened by itself as /dev/tty, or by name to read.
    private static let readers: [[Int32: Held?]] = [
        [3: Held(path: "/dev/tty")], [11: Held(path: "/dev/tty", writes: false)],
        [4: Held(path: device, writes: false)],
        [1: Held(path: "pipe:5", reads: false), 2: Held(path: "pipe:6", reads: false), 9: Held(path: "/dev/tty", writes: false)],
    ]
    /// And ways to hold it only to print there. Node and Bun open it again
    /// by name, for both ways, for whichever of their outputs is the terminal.
    private static let printers: [[Int32: Held?]] = [
        [:], [4: Held(path: device)], [4: Held(path: device, reads: false)], [7: Held(path: "/dev/tty", reads: false)],
        [1: Held(path: "pipe:5", reads: false), 11: Held(path: device)], [5: Held(path: "/dev/ttys009", writes: false)],
        [1: Held(path: "pipe:5", reads: false), 2: Held(path: "pipe:6", reads: false)],
        [1: nil, 2: nil, 8: Held(path: "/home/a/log")],
    ]

    @Test func whateverItSaysOfItselfItMustReadThisTerminal() {
        for input in ["pipe:12", "socket:3", "/dev/null", "/dev/ttys009", "/dev/pts/2", ""] {
            #expect(!takes([one(700, "codex", input: input)]), "\(input)")
        }
        #expect(takes([one(700, "codex", input: "/dev/tty")]))
    }

    /// As `cat notes | claude` does: it opens the terminal for the keyboard.
    /// One that did not would leave what is typed for the shell.
    @Test func anAgentWhoseInputIsPipedInTakesKeysOnlyIfItReadsThem() {
        for input in ["pipe:4", "/dev/null", "/home/a/notes"] {
            for open in Self.readers {
                #expect(takes([one(700, "claude", input: input, open: open)], 700, .claudeCode), "\(input) \(open)")
                // A server says it is one, whatever it holds.
                #expect(!takes([one(700, "claude -p hi", input: input, open: open)], 700, .claudeCode))
            }
            for open in Self.printers {
                #expect(!takes([one(700, "claude", input: input, open: open)], 700, .claudeCode), "\(input) \(open)")
            }
        }
    }

    @Test func aChildThatReadsTheTerminalByItselfIsARival() {
        // Its standard input is a pipe, and what is typed still goes to it.
        // So the same tool started by the target, and even one that says it
        // is a server, is no worker of the target's while it holds that.
        for args in ["claude --resume x", "codex", "opencode", "claude mcp serve"] {
            let tool = Self.tool(args), name = String(args.split(separator: " ")[0])
            func made(_ open: [Int32: Held?]) -> [Made] {
                [one(700, name, front: 700), one(705, "sh -c x", from: 700, group: 700, front: 700),
                 one(710, args, from: 705, group: 700, front: 700, input: "pipe:12", open: open)]
            }
            for open in Self.readers + [[1: nil, 2: nil, 4: Held(path: Self.device)]] {
                #expect(!takes(made(open), 700, tool), "\(args) \(open)")
            }
            for open in Self.printers { #expect(takes(made(open), 700, tool), "\(args) \(open)") }
        }
        // Nor is the inner one's own row answered, however soon it was
        // started: the outer one reads the terminal as well.
        #expect(!takes([
            one(700, "claude", front: 700, started: 1000),
            one(710, "claude --resume x", from: 700, group: 700, front: 700, started: 1002, input: "pipe:1", open: Self.readers[0]),
        ], 710, .claudeCode))
    }

    // MARK: - Workers, and rows found by directory

    @Test func anAgentsOwnWorkersDoNotTakeItsKeysAway() {
        // OpenCode runs its language servers with its own program, and those
        // may run more. The same name, started by it, and no terminal.
        func made(from parent: Int = 710, input: String = "pipe:12") -> [Made] {
            [one(700, "opencode", front: 700),
             one(710, "/x/opencode /y/language-server --stdio", from: 700, group: 700, front: 700, input: "pipe:12"),
             one(711, "/x/opencode /y/worker.js", from: parent, group: 700, front: 700, input: input)]
        }
        #expect(takes(made(), 700, .openCode))
        // One that is not its own, or that reads the terminal, is another.
        #expect(!takes(made(from: 610), 700, .openCode))
        #expect(!takes(made(input: Self.device), 700, .openCode))
    }

    @Test func aWorkerFoundInTheDirectoryStandsForItsAgent() {
        // OpenCode's and the Kimi family's rows are found by a process of the
        // name in their directory, which can be a worker.
        func made(_ agent: Made, from parent: Int = 700) -> [Made] {
            [agent, one(710, "/x/opencode run /y/pyright.js --stdio", from: parent, group: 700, front: 700, input: "pipe:12"),
             one(711, "/x/opencode /y/worker.js", from: 710, group: 700, front: 700, input: "pipe:12")]
        }
        for pid in [700, 710, 711] { #expect(takes(made(one(700, "opencode", front: 700)), pid, .openCode), "\(pid)") }
        // Its agent is then held to all of it: in front, and alone.
        for spoiled in [one(700, "opencode", front: 700, state: .stopped), one(700, "opencode", front: 610),
                        one(700, "opencode", front: 700, input: "/dev/ttys009")] {
            #expect(!takes(made(spoiled), 711, .openCode))
        }
        #expect(!takes(made(one(700, "opencode", front: 700)) + [one(720, "claude", front: 700)], 711, .openCode))
        // With no agent of that name above it on the terminal, it is alone
        // with nobody to stand for.
        #expect(!takes(made(one(700, "opencode", front: 700), from: 610), 711, .openCode))
        // Every other tool's row names its own process, by a record or a
        // file it holds, so a child that reads no terminal is a session of
        // its own, and the prompt on the screen is another's.
        for name in ["claude", "codex", "grok", "agy"] {
            let made = [
                one(700, name, front: 700),
                one(710, name + " --input-format stream-json", from: 700, group: 700, front: 700, input: "pipe:12"),
            ]
            #expect(!takes(made, 710, Self.tool(name)), "\(name)")
            #expect(takes(made, 700, Self.tool(name)), "\(name)")
        }
    }

    @Test func aServiceStandsForTheAgentThatStartedIt() {
        // OpenCode 2 starts its background service from the project's
        // directory and off its terminal.
        func service(_ args: String = "opencode serve --service", from parent: Int = 700, uid: uid_t = getuid()) -> Made {
            Made(pid: 720, args: args, parent: parent, uid: uid, input: "/dev/null", terminal: nil)
        }
        let agent = one(700, "opencode")
        #expect(takes([agent, service()], 720, .openCode))
        // Still only into an agent in front and alone.
        #expect(!takes([one(700, "opencode", state: .stopped), service()], 720, .openCode))
        #expect(!takes([one(700, "opencode", front: 610), service()], 720, .openCode))
        #expect(!takes([agent, service(), one(730, "codex")], 720, .openCode))
        // The one that started it has gone, or it is somebody else's, or
        // another agent has the terminal.
        #expect(!takes([agent, service(from: 1)], 720, .openCode))
        #expect(!takes([agent, service(from: 610)], 720, .openCode))
        #expect(!takes([one(700, "claude"), service()], 720, .openCode))
        #expect(!takes([agent, service(uid: getuid() + 1)], 720, .openCode))
        #expect(!takes([agent, service()], 720, .kimiCode))
        // For a tool whose rows name their own process it stands for nobody.
        for name in ["claude", "codex", "grok", "agy"] {
            #expect(!takes([one(700, name), service(name + " serve --service")], 720, Self.tool(name)), "\(name)")
        }
    }

    /// Codex runs its sessions in a server in the background, which is the
    /// process their rollouts lead to. It has no terminal, and stands for
    /// no program that does: that one may be showing any of them.
    @Test func codexsOwnServerIsNeverTheProgramOnTheTerminal() {
        let server = Made(pid: 720, args: "codex app-server --listen unix:// --managed-daemon", parent: 700,
                          input: "/dev/null", terminal: nil)
        #expect(!takes([one(700, "codex"), server], 720))
        #expect(takes([one(700, "codex"), server], 700))
        #expect(!takes([one(700, "codex app-server --listen unix://")]))
    }

    // MARK: - What cannot be told

    @Test func anAgentThatHasEndedIsNoRival() {
        #expect(takes([one(700, "codex", front: 700), one(710, "claude", from: 700, state: .ended)]))
        #expect(!takes([one(700, "codex", front: 700), one(710, "claude", from: 700, state: .stopped)]))
    }

    @Test func whateverCannotBeToldTypesNothing() {
        let made = [one(700, "codex", front: 700),
                    one(710, "claude mcp serve", from: 700, group: 700, front: 700, input: "pipe:1")]
        #expect(takes(made))
        // The processes, what one of them holds, or any one descriptor.
        var kernel = MadeTerminal.kernel(made)
        kernel.onTerminal = { _ in nil }
        #expect(!TerminalInput.goes(to: 700, of: .codex, at: Self.device, kernel: kernel))
        for unread in [700, 710] {
            var kernel = MadeTerminal.kernel(made)
            let descriptors = kernel.descriptors
            kernel.descriptors = { $0 == unread ? nil : descriptors($0) }
            #expect(!TerminalInput.goes(to: 700, of: .codex, at: Self.device, kernel: kernel), "\(unread)")
        }
        // More than any terminal has is no terminal to judge.
        let crowd = (0..<TerminalInput.maxProcesses).map { one(2000 + $0, "sleep 60", group: 610) }
        #expect(!takes(made + crowd))
        #expect(takes(made + crowd.dropLast(3)))
    }

    /// Another user's arguments cannot be read, so its program's own name is
    /// all there is to go by. One that runs scripts may be running an agent.
    @Test func aProcessOfAnotherUserIsKnownByItsProgram() {
        func beside(_ command: String, file: String? = nil) -> [Made] {
            var other = one(710, command, from: 610, group: 710, front: 700)
            (other.uid, other.isReadable, other.command, other.file) = (0, false, command, file ?? "/x/\(command)")
            return [one(700, "codex", front: 700), other]
        }
        for command in ["codex", "claude", "node", "bun"] { #expect(!takes(beside(command)), "\(command)") }
        #expect(!takes(beside("agent", file: "/x/grok-1.0.116-macos-aarch64")))
        #expect(!takes(beside("2.1.233", file: "/x/claude/versions/2.1.233")))
        // iTerm2 starts every session through root's login.
        for command in ["login", "sudo", "zsh"] { #expect(takes(beside(command)), "\(command)") }
    }

    @Test func anAgentIsKnownByAnyNameItGoesBy() {
        func name(_ args: String, command: String = "node", file: String? = nil) -> String? {
            TerminalInput.agent(words: args.split(separator: " ").map(String.init), commandName: command, file: file, wasRead: true)
        }
        #expect(name("/opt/x/bin/claude --resume") == "claude")
        // Named after its version, and called claude by its first argument.
        #expect(name("claude", command: "2.1.233", file: "/x/claude/versions/2.1.233") == "claude")
        // Or not called anything but that, as one is that another starts.
        #expect(name("/x/claude/versions/2.1.233 --agent-id a", command: "2.1.233", file: "/x/claude/versions/2.1.233") == "claude")
        #expect(name("rg --files", command: "2.1.233", file: "/x/claude/versions/2.1.233") == nil)
        #expect(name("renamed by itself", command: "codex") == "codex")
        #expect(name("node /x/bearcode-cli/apps/kimi-code/dist/main.mjs") == "bearcode")
        #expect(name("claude fix bearcode-cli/apps/kimi-code/dist/main.mjs", command: "claude") == "claude")
        // Grok's program carries its version, and a link to it may have any name.
        #expect(name("agent", command: "agent", file: "/x/grok-1.0.116-macos-aarch64") == "grok")
        for other in ["/bin/zsh -c codex", "node /x/server.js claude", "vim codex"] { #expect(name(other) == nil, "\(other)") }
        // Codex's own helper beside it is no second Codex.
        #expect(name("/x/bin/codex-code-mode-host", command: "codex-code-mode-", file: "/x/bin/codex-code-mode-host") == nil)
        #expect(name("grok-notes", command: "grok-notes", file: "/x/grok-notes") == nil)
    }
}

/// The same two tables, in the helper and here: which words make an agent a
/// server, and which of its options take a value. One that learns of a new
/// one must teach the other.
@Suite(.enabled(if: pythonAvailable)) struct TerminalInputHelperTests {
    @Test func theHelperKnowsTheSameServersAndOptions() throws {
        struct Tables: Decodable {
            let agents: [String], servers: [String: [String]], options: [String: String]
            let shells: [String], runners: [String], seconds: Double, bearcode: String, most: Int
        }
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", "-c", """
            import importlib.util, json, sys
            spec = importlib.util.spec_from_file_location("helper", sys.argv[1])
            helper = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(helper)
            print(json.dumps({"agents": helper.AGENT_COMMANDS, "servers": helper.SERVER_WORDS,
                              "options": helper.VALUE_OPTIONS, "shells": helper.SHELLS,
                              "runners": helper.SCRIPT_RUNNERS, "seconds": helper.LAUNCH_SECONDS,
                              "bearcode": helper.BEARCODE_ARGS, "most": helper.MAX_ON_TERMINAL}))
            """, script.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let said = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let theirs = try JSONDecoder().decode(Tables.self, from: said)
        #expect(Set(theirs.agents) == Set(TerminalInput.agents))
        #expect(theirs.servers == TerminalInput.serverWords)
        #expect(theirs.options == TerminalInput.valueOptions)
        #expect(theirs.shells == TerminalInput.shells)
        #expect(theirs.runners == TerminalInput.scriptRunners)
        #expect(theirs.seconds == TerminalInput.launchSeconds)
        #expect(theirs.bearcode == KimiMonitor.BearCode.commandPattern)
        #expect(theirs.most == TerminalInput.maxProcesses)
    }
}

/// The check against real processes on a real terminal, as this Mac's own
/// kernel describes them.
@Suite(.enabled(if: pythonAvailable)) struct RealTerminalTests {
    /// A session with a terminal, a shell's part in it (which group is in
    /// front), and agents that are really a shell asleep. One that is
    /// "piped" is a shell too, does what it is then told through its input,
    /// and prints to the terminal. Every order is answered once it is done.
    private static let script = #"""
        import ctypes, fcntl, json, os, signal, subprocess, sys, tempfile, termios, time
        inner = os.fork()
        if inner:
            os.waitpid(inner, 0)
            os._exit(0)
        os.setsid()
        master, slave = os.openpty()
        device, other = os.ttyname(slave), os.ttyname(os.openpty()[1])
        terminal = os.open(device, os.O_RDWR)
        fcntl.ioctl(terminal, termios.TIOCSCTTY, 0)
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        children, pipes = {}, {}
        def start(name, group, arguments, **files):
            group = children.get(group, 0)
            child = subprocess.Popen([name] + arguments, executable="/bin/sh",
                                     preexec_fn=lambda: os.setpgid(0, group), **files)
            children[name] = child.pid
            return child
        def say(name, words):
            # Until it has done that, and has become what it will stay: sh
            # is another shell first.
            done = os.path.join(tempfile.mkdtemp(), "done")
            pipes[name].write(("%s; : > %s\n" % (words, done)).encode())
            pipes[name].flush()
            while not os.path.exists(done):
                time.sleep(0.005)
        def answer():
            print(json.dumps({"device": device, "other": other, "pids": children}), flush=True)
        answer()
        for line in sys.stdin:
            order, name, rest = json.loads(line)
            if order == "run":
                ready, tell = os.pipe()
                start(name, rest, ["-c", "echo >&%d; exec %d>&-; sleep 60; :" % (tell, tell)], stdin=terminal,
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, pass_fds=(tell,))
                os.read(ready, 1)
                os.close(ready), os.close(tell)
            elif order == "pipe":
                pipes[name] = start(name, rest, ["-s", "mcp", "serve"] if rest else ["-s"], stdin=subprocess.PIPE,
                                    stdout=terminal, stderr=terminal).stdin
                say(name, ":")
            elif order == "say":
                say(name, rest)
            elif order == "front":
                os.tcsetpgrp(terminal, os.getpgid(children[name]) if name else os.getpgrp())
            elif order == "revoke":
                ctypes.CDLL(None).revoke(name.encode())
            elif order == "stop":
                os.kill(children[name], signal.SIGSTOP)
                os.waitpid(children[name], os.WUNTRACED)
            answer()
        for pid in children.values():
            try:
                os.killpg(os.getpgid(pid), signal.SIGKILL)
            except OSError:
                pass
        """#

    private final class Session {
        private struct Answer: Decodable { let device: String, other: String, pids: [String: Int] }
        private let process = Process(), orders = Pipe(), answers = Pipe()
        private var last = Answer(device: "", other: "", pids: [:])
        var device: String { last.device }
        /// A second terminal, of nobody's.
        var other: String { last.other }

        init() throws {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", "-B", "-W", "ignore", "-c", RealTerminalTests.script]
            process.standardInput = orders
            process.standardOutput = answers
            try process.run()
            try hear()
        }

        deinit {
            try? orders.fileHandleForWriting.close()
            process.waitUntilExit()
        }

        private func hear() throws {
            var line = Data()
            while let byte = try answers.fileHandleForReading.read(upToCount: 1), byte != Data("\n".utf8) { line += byte }
            last = try JSONDecoder().decode(Answer.self, from: line)
        }

        /// "run" and "pipe" start an agent, in the group of `rest` when it
        /// names one.
        func tell(_ order: String, _ name: String, _ rest: String = "") throws {
            try orders.fileHandleForWriting.write(contentsOf: JSONEncoder().encode([order, name, rest]) + Data("\n".utf8))
            try hear()
        }

        func takesKeys(_ name: String, as tool: AgentTool? = nil) throws -> Bool {
            let pid = try #require(last.pids[name])
            return TerminalInput.goes(to: pid, of: try #require(tool ?? ProbeResult.tool(forProcess: name)), at: device)
        }
    }

    @Test func onlyTheOneAgentInFrontTakesKeys() throws {
        let session = try Session()
        try session.tell("run", "codex")
        try session.tell("front", "codex")
        #expect(try session.takesKeys("codex"))
        // Not as another tool's, in the background, or stopped.
        #expect(try !session.takesKeys("codex", as: .claudeCode))
        try session.tell("front", "")
        #expect(try !session.takesKeys("codex"))
        try session.tell("front", "codex")
        #expect(try session.takesKeys("codex"))
        try session.tell("stop", "codex")
        #expect(try !session.takesKeys("codex"))
        // Suspended, with another started after it.
        try session.tell("run", "claude")
        try session.tell("front", "claude")
        #expect(try !session.takesKeys("codex"))
        #expect(try !session.takesKeys("claude"))
    }

    @Test func twoAgentsInOneGroupNeitherTakeKeys() throws {
        let session = try Session()
        try session.tell("run", "claude")
        try session.tell("front", "claude")
        #expect(try session.takesKeys("claude"))
        try session.tell("run", "codex", "claude")
        #expect(try !session.takesKeys("claude"))
        #expect(try !session.takesKeys("codex"))
    }

    @Test func whatAServerHoldsOpenIsSeen() throws {
        // In the group of the agent it belongs to, as most of them are.
        let session = try Session()
        try session.tell("run", "codex")
        try session.tell("front", "codex")
        try session.tell("pipe", "claude", "codex")
        for (words, expected) in [
            (":", true), ("exec 4<>\(session.device)", true), ("exec 4</dev/tty", false), ("exec 4<>/dev/tty", false),
            ("exec 4>/dev/tty", true), ("exec 4<\(session.device)", false), ("exec 4<&-", true),
            ("exec 4<>\(session.device) >/dev/null 2>&1", false),
        ] {
            try session.tell("say", "claude", words)
            #expect(try session.takesKeys("codex") == expected, "\(words)")
        }
    }

    /// Codex's server keeps the terminal it was started from open after that
    /// one is gone. Such a descriptor can no longer be looked at, and nothing
    /// is read by it either.
    @Test func aTerminalThatIsGoneIsNotRead() throws {
        let session = try Session()
        try session.tell("run", "codex")
        try session.tell("front", "codex")
        try session.tell("pipe", "claude", "codex")
        try session.tell("say", "claude", "exec 4<>\(session.other)")
        #expect(try session.takesKeys("codex"))
        try session.tell("revoke", session.other)
        #expect(try session.takesKeys("codex"))
    }

    @Test func anAgentWithItsInputPipedInTakesKeysWhileItReadsThem() throws {
        let session = try Session()
        try session.tell("pipe", "codex")
        try session.tell("front", "codex")
        for (words, expected) in [
            (":", false), ("exec 4</dev/tty", true), ("exec 4<&-", false), ("exec 4<>\(session.device)", false),
            ("exec 4<>/dev/tty", true),
        ] {
            try session.tell("say", "codex", words)
            #expect(try session.takesKeys("codex") == expected, "\(words)")
        }
    }

    /// The kernel's account of this very process, by both of its own
    /// questions, and of one that is not there.
    @Test func theKernelDescribesAProcess() throws {
        let kernel = TerminalInput.Kernel.live, me = Int(getpid())
        let row = try #require(kernel.process(me))
        #expect(row.pid == me && row.parent == Int(getppid()) && row.uid == getuid() && row.group == Int(getpgrp()))
        #expect(row.state == .running && row.words == CommandLine.arguments.flatMap { $0.split(separator: " ").map(String.init) })
        #expect(abs(try #require(row.startedAt).timeIntervalSince(try #require(ProcessIdentity.facts(pid: me)).startedAt)) < 0.001)
        let file = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer { close(file) }
        #expect(kernel.descriptors(me)?[file] == TerminalInput.Descriptor(path: "/dev/null", writes: false))
        for nobody in [0, -1, Int(Int32.max), Int.max] {
            #expect(kernel.process(nobody) == nil && kernel.descriptors(nobody) == nil, "\(nobody)")
        }
        #expect(kernel.onTerminal("/dev/null")?.isEmpty != false)
        #expect(kernel.onTerminal("/nope") == nil)
        #expect(kernel.onTerminal(FileManager.default.temporaryDirectory.path) == nil)
    }
}
