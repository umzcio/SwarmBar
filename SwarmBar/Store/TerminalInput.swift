import Darwin
import Foundation

/// Who takes what is typed at a terminal on this Mac.
///
/// An answer or a reply is bytes written to a terminal, and they go to
/// whatever reads it, which need not be the process its row was found by. A
/// suspended agent leaves its terminal to the shell, which runs a pasted
/// reply as a command, or to another agent started after it, whose own
/// prompt then takes the answer. One agent started by another shares its
/// terminal, and as a rule its process group too. So nothing is typed until
/// the session's own process is known to be running, in the terminal's
/// foreground group, reading that terminal and no server, and to be the only
/// agent there but for the ones proved to take no keys.
///
/// This is the helper's rule for a pane on a host (`target_still_there`),
/// exceptions included, and the two are tested on the same cases. It asks
/// the kernel itself, since ps and lsof take longer than there should be
/// between this look and the script that types. Whatever cannot be told
/// counts against typing.
///
/// One part of that rule has no counterpart here. The helper refuses a pane
/// when tmux hands what is typed there to other panes too. In iTerm2 that is
/// Broadcast Input, and it takes in what a script writes: while it is on, a
/// `y` or a whole reply goes to every session that takes part, whose screens
/// and readers nobody looked at, and a shell among them runs the reply.
/// Neither AppleScript nor the kernel can tell whether it is on. Only
/// iTerm2's Python API can, which is off unless a person has enabled it. So
/// it is up to the one who turned Broadcast Input on, for a window at a time
/// and for all that is typed there.
enum TerminalInput {
    /// One process, as far as this needs to know it.
    struct Row: Equatable, Sendable {
        enum State: Sendable { case running, stopped, ended }

        var pid: Int
        var parent: Int
        /// Whom it acts as.
        var uid: uid_t
        var group: Int
        /// The group its terminal hands what is typed to, 0 or less for none.
        var foreground: Int
        var state: State
        var startedAt: Date?
        /// Its arguments as ps prints them, split at every blank: where one
        /// argument ends cannot always be told, since a process may put any
        /// text in their place.
        var words: [String]
        /// The agent it is, or nil.
        var name: String?

        /// `arguments` is nil when they could not be read, as another
        /// user's cannot, and `file` is the program that really runs.
        init(
            pid: Int, parent: Int, uid: uid_t, group: Int, foreground: Int, state: State, startedAt: Date?,
            arguments: [String]?, commandName: String, file: String?
        ) {
            self.pid = pid
            self.parent = parent
            self.uid = uid
            self.group = group
            self.foreground = foreground
            self.state = state
            self.startedAt = startedAt
            words = (arguments ?? []).joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
            name = TerminalInput.agent(words: words, commandName: commandName, file: file, wasRead: arguments != nil)
        }
    }

    /// One thing a process holds open.
    struct Descriptor: Equatable, Sendable {
        /// The path it was opened under, or which pipe or socket it is
        /// ("pipe:" or "socket:" and a number, where that can be told), or ""
        /// for anything else.
        var path: String
        var reads = true
        var writes = true
    }

    /// The kernel's records. A test hands in a table of its own.
    struct Kernel: Sendable {
        /// Every process whose controlling terminal is this device, or nil
        /// when that could not be read.
        var onTerminal: @Sendable (String) -> [Row]?
        var process: @Sendable (Int) -> Row?
        /// All that a process holds open, by number, or nil when that could
        /// not be read.
        var descriptors: @Sendable (Int) -> [Int32: Descriptor]?
    }

    /// How many processes a terminal may have for it to be judged at all.
    static let maxProcesses = 1024

    /// Whether what is typed at `device` ("/dev/ttys004") now goes to `pid`,
    /// an agent of `tool` run by this user, and to no other agent.
    static func goes(to pid: Int, of tool: AgentTool, at device: String, kernel: Kernel = .live) -> Bool {
        guard let all = kernel.onTerminal(device), all.count <= maxProcesses else { return false }
        let look = Look(device: device, kernel: kernel, rows: Dictionary(all.map { ($0.pid, $0) }) { $1 })
        let found = foundByDirectory.contains(tool) ? look.standIn(for: pid) : look.rows[pid]
        guard let target = found, target.uid == getuid(),
              let name = target.name, ProbeResult.tool(forProcess: name) == tool,
              target.state == .running, target.group > 0, target.group == target.foreground,
              !isServer(target), look.reads(target) == true
        else { return false }
        return look.rows.values.allSatisfy { other in
            other.pid == target.pid || other.name == nil || other.state == .ended
                || look.isNoRival(other, of: target)
        }
    }

    /// The tools whose sessions are matched to a process by its name and
    /// working directory, so a process found for one may be a worker of the
    /// agent's. Every other row is found by the one process that has its
    /// session, from a record of the tool's or a file it holds, and that
    /// process stands for no other. For Codex it is as a rule not the one on
    /// the terminal: since 0.157 its sessions run in a server in the
    /// background, one for all of a home's, and the program that started it
    /// may be showing any of them.
    private static let foundByDirectory: Set<AgentTool> = [.kimiCode, .bearCode, .openCode]

    /// How far up a process's parents are followed.
    private static let ancestryLimit = 32

    // MARK: - One look at a terminal

    /// What one look needs of a terminal's processes, each asked for once.
    private final class Look {
        let device: String
        let kernel: Kernel
        let rows: [Int: Row]
        private var held: [Int: [Int32: Descriptor]?] = [:]

        init(device: String, kernel: Kernel, rows: [Int: Row]) {
            self.device = device
            self.kernel = kernel
            self.rows = rows
        }

        private func descriptors(_ row: Row) -> [Int32: Descriptor]? {
            if let known = held[row.pid] { return known }
            let found = kernel.descriptors(row.pid)
            held[row.pid] = .some(found)
            return found
        }

        /// Whether a process takes what is typed at the terminal, or nil
        /// when that cannot be told.
        func reads(_ row: Row) -> Bool? { TerminalInput.reads(descriptors(row), device: device) }

        private func input(_ row: Row) -> String? { descriptors(row)?[0]?.path }

        /// The process on the terminal that one found by its directory means:
        /// that one or, when it is something its agent started, the nearest
        /// one above it of the same name that reads the terminal. OpenCode
        /// starts its background service in the project's directory, off the
        /// terminal, and runs its language servers with its own program.
        func standIn(for pid: Int) -> Row? {
            guard let first = rows[pid] ?? kernel.process(pid), let name = first.name else { return nil }
            var row = first
            for _ in 0..<ancestryLimit {
                if row.name == name, row.uid == first.uid, rows[row.pid] != nil, reads(row) != false { return row }
                guard let parent = rows[row.parent] ?? kernel.process(row.parent) else { return nil }
                row = parent
            }
            return nil
        }

        /// Whether `row` was started by process `pid`, directly or through
        /// others on the terminal.
        private func descends(_ row: Row, from pid: Int) -> Bool {
            var row = row
            for _ in 0..<ancestryLimit {
                if row.parent == pid { return true }
                guard let above = rows[row.parent] else { return false }
                row = above
            }
            return false
        }

        /// Whether another agent on the target's terminal is proved not to
        /// be the one that would take what is typed there.
        ///
        /// Either it holds nothing open that it could read the terminal by,
        /// and says it is a server or is the target's own worker, the same
        /// program started by it. Without one of those it may only not have
        /// opened the terminal yet. Or the two are one agent and its
        /// launcher. Anything less and the prompt on the screen may be its.
        func isNoRival(_ other: Row, of target: Row) -> Bool {
            let isSame = other.name == target.name
            if reads(other) == false, isServer(other) || isSame && descends(other, from: target.pid) { return true }
            return isSame && (launched(other, target) || launched(target, other))
        }

        /// Whether `parent` is only what `child`, an agent of the same name,
        /// was started by, so that the two are one session: an npm shim or a
        /// version manager's goes by its tool's name too. The child must be
        /// its own, directly or through others here, the same user's, and in
        /// the same process group.
        ///
        /// A shell script is no agent, whatever it did first and however
        /// long that took. (The Mac calls one after its shell, so it has the
        /// name only if it took it.) Anything else may be the agent itself,
        /// which can start another. So it must have acted as a launcher
        /// does: started the child right after itself, with its own standard
        /// input, and through nothing but the tool's own scripts, if through
        /// anything. One agent's tools start another by a shell's -c or with
        /// other input, and what a model reads can have it do that within
        /// seconds.
        private func launched(_ parent: Row, _ child: Row) -> Bool {
            guard child.uid == parent.uid, child.group == parent.group, descends(child, from: parent.pid),
                  let name = parent.name
            else { return false }
            if let runner = scriptRunner(parent, name: name), shells.contains(runner) { return true }
            var between = child.parent
            while between != parent.pid {
                guard let row = rows[between], scriptRunner(row, name: name) != nil else { return false }
                between = row.parent
            }
            guard let given = input(child), given == input(parent), isPassedOn(given),
                  let began = parent.startedAt, let followed = child.startedAt
            else { return false }
            return (0...launchSeconds).contains(followed.timeIntervalSince(began))
        }
    }

    /// A launcher starts its agent as soon as it runs itself. One agent that
    /// starts another has been talked to first.
    static let launchSeconds: TimeInterval = 5

    /// Whether this standard input, when a process and its child share it,
    /// shows that the one handed it to the other: the terminal does, and one
    /// and the same pipe or socket. Two of them given /dev/null do not.
    private static func isPassedOn(_ path: String) -> Bool {
        !["", "/dev/null", "pipe:", "socket:"].contains(path)
    }

    /// Whether a process takes what is typed at `device`, its own terminal,
    /// by what it holds open. Nil when that cannot be told.
    ///
    /// One that has the terminal as its standard input does. With its input
    /// piped in, an agent opens the terminal by itself for the keyboard, as
    /// /dev/tty, and holds that for as long as it runs. One that only prints
    /// there may hold the terminal a second time as well: Node and Bun open
    /// it again, by its name and for both ways, for an output or error that
    /// leads to it. So a descriptor like that says nothing beside such an
    /// output, and without one it is a doubt.
    private static func reads(_ held: [Int32: Descriptor]?, device: String) -> Bool? {
        guard let held else { return nil }
        let ours = [device, "/dev/tty"], input = held[0]?.path
        if let input, ours.contains(input) { return true }
        let others = held.filter { $0.key > 2 && ours.contains($0.value.path) && $0.value.reads }.values
        if others.contains(where: { $0 != Descriptor(path: device) }) { return true }
        guard let input, input == "/dev/null" || input.hasPrefix("pipe:") || input.hasPrefix("socket:")
        else { return nil }
        let prints = [1, 2].contains { held[$0].map { ours.contains($0.path) } ?? false }
        return prints || others.isEmpty ? false : nil
    }

    // MARK: - What a process is

    /// What an agent's process goes by, for every tool.
    static let agents = ["claude", "codex", "kimi", "kimi-code", "opencode", "grok", "agy", "bearcode"]

    /// The agent a process is, or nil: by its first argument, which is what a
    /// process that renames itself changes, by the kernel's name for it, or
    /// by its program's file. BearCode may run as a bare node process, told
    /// by its script. Grok's file carries its version, and a link to it may
    /// go by another name. A Claude Code that another one starts, by its
    /// program's own path, is only told by where that is, since the file is
    /// named for its version. The same file under another name is something
    /// it does for itself, such as a search.
    ///
    /// Without its arguments, the file is all there is to go by, and one
    /// that runs a script may be running any, so it counts as an agent under
    /// its own name.
    static func agent(words: [String], commandName: String, file: String?, wasRead: Bool) -> String? {
        let names = [words.first, commandName, file].compactMap { $0.map(lastPart) }
        if let name = names.first(where: agents.contains) { return name }
        if words.joined(separator: " ").contains(KimiMonitor.BearCode.commandPattern) {
            return KimiMonitor.BearCode.processName
        }
        if let file, lastPart(file).firstMatch(of: #/^grok-[0-9]/#) != nil { return "grok" }
        if let program = wasRead ? words.first : file, isClaudesOwnFile(program) { return "claude" }
        return !wasRead && ["node", "bun"].contains(commandName) ? commandName : nil
    }

    private static func isClaudesOwnFile(_ path: String) -> Bool { path.contains("/claude/versions/") }

    private static func lastPart(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// How each agent is started when it is there for another program, or
    /// answers once and ends, rather than to talk to a person: an agent often
    /// runs another as its MCP server. From each tool's own help, and only
    /// what says so plainly. The first words after the program and its own
    /// options.
    static let serverWords: [String: [String]] = [
        "codex": ["mcp-server", "app-server", "exec-server", "exec", "e", "proto"],
        "claude": ["mcp serve", "-p", "--print", "--input-format"],
        "kimi": ["acp", "-p", "--prompt"],
        "kimi-code": ["acp", "-p", "--prompt"],
        "bearcode": ["acp", "-p", "--prompt"],
        "opencode": ["serve", "acp", "run"],
        "grok": ["agent", "-p", "--single", "--prompt-file", "--prompt-json"],
        "agy": ["acp", "server", "-p", "--print", "--prompt", "--input-format"],
    ]

    /// The options of each that take the next word as their value, from the
    /// same help. Not one whose value may hold spaces, as a prompt does or a
    /// pattern like Bash(mkdir -p *): where it ends cannot be told. An option
    /// that is not here leaves its value to be read as the start of a
    /// prompt, so as no server.
    static let valueOptions: [String: String] = [
        "codex": "-c --config --enable --disable --remote --remote-auth-token-env --env -i --image -m --model "
            + "--local-provider -p --profile -s --sandbox -C --cd --add-dir -a --ask-for-approval",
        "claude": "--add-dir --agent --append-system-prompt-file --betas --debug-file --effort --fallback-model "
            + "--file --max-budget-usd --max-turns --mcp-config --model --output-format --permission-mode "
            + "--permission-prompt-tool --plugin-dir -r --resume --session-id --setting-sources --settings "
            + "--system-prompt-file --tools",
        "kimi": kimiValueOptions,
        "kimi-code": kimiValueOptions,
        "bearcode": kimiValueOptions,
        "opencode": "--server --port --hostname -s --session -m --model --agent --log-level",
        "grok": "--add-dir --agent --cwd --debug-file --leader-socket -m --model --max-turns --output-format "
            + "--permission-mode -r --resume --reasoning-effort --effort -s --session-id --sandbox "
            + "--system-prompt-file --tools --worktree-ref",
        "agy": "--add-dir --agent --conversation --effort --hub-port --log-file --mode --model --output-format "
            + "--print-timeout --project -r --resume --settings",
    ]
    private static let kimiValueOptions =
        "-S --session -r --resume -m --model --output-format --skills-dir --agent "
        + "--agent-file --add-dir --environment --environment-cwd --worktree-base"

    /// Whether an agent's arguments say it is there for another program
    /// (`serverWords`), whichever options of its own come before that. One
    /// that renamed itself says nothing.
    static func isServer(_ row: Row) -> Bool {
        guard let name = row.name,
              let program = row.words.firstIndex(where: {
                  lastPart($0) == name || $0.hasSuffix(KimiMonitor.BearCode.commandPattern) || isClaudesOwnFile($0)
              })
        else { return false }
        let known = (serverWords[name] ?? []).map { $0.split(separator: " ").map(String.init) }
        let valued = (valueOptions[name] ?? "").split(separator: " ").map(String.init)
        var words = row.words[(program + 1)...]
        while let first = words.first {
            // --print=x says what --print x does.
            let said = [String(first.prefix { $0 != "=" })] + words.dropFirst()
            if known.contains(where: { said.starts(with: $0) }) { return true }
            guard first.hasPrefix("-"), first != "--" else { return false }
            let next = words.dropFirst().first
            words = words.dropFirst(valued.contains(first) && next?.hasPrefix("-") == false ? 2 : 1)
        }
        return false
    }

    /// What a tool's launcher may be a script for. No agent is a shell
    /// script, but one may be node's.
    static let shells = ["sh", "bash", "dash", "zsh", "ksh", "fish"]
    static let scriptRunners = shells + ["node", "bun"]

    /// What runs the script this process is, when the script goes by `name`,
    /// as a tool's own launchers do: "bash" for "/bin/bash /home/a/bin/codex",
    /// "node" for "node /x/codex.js". Nil for anything else.
    private static func scriptRunner(_ row: Row, name: String) -> String? {
        var words = row.words[...]
        guard let runner = words.popFirst().map(lastPart), scriptRunners.contains(runner) else { return nil }
        // "#!/bin/sh -e" puts an option first. Not one with a c in it, which
        // may be the -c that runs a command: an agent's own tools use that.
        while shells.contains(runner), let first = words.first, first.hasPrefix("-"), !first.contains("c") {
            words.removeFirst()
        }
        return words.first.map { (lastPart($0) as NSString).deletingPathExtension } == name ? runner : nil
    }
}

// MARK: - The kernel's own records

extension TerminalInput.Kernel {
    static let live = TerminalInput.Kernel(
        onTerminal: { device in
            var info = stat()
            guard stat(device, &info) == 0, info.st_mode & S_IFMT == S_IFCHR else { return nil }
            return processes([CTL_KERN, KERN_PROC, KERN_PROC_TTY, info.st_rdev])?.map(row)
        },
        process: { pid in
            guard let pid = pid_t(processID: pid) else { return nil }
            return processes([CTL_KERN, KERN_PROC, KERN_PROC_PID, pid])?.first { $0.kp_proc.p_pid == pid }.map(row)
        },
        descriptors: { pid in pid_t(processID: pid).flatMap(held) })

    /// The processes a kern.proc query names, or nil when it failed.
    private static func processes(_ query: [Int32]) -> [kinfo_proc]? {
        var query = query
        let stride = MemoryLayout<kinfo_proc>.stride
        // Some may start between the two questions, so room is left for
        // them, and it is asked again when that was not enough.
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&query, u_int(query.count), nil, &size, nil, 0) == 0 else { return nil }
            var found = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
            size = found.count * stride
            if sysctl(&query, u_int(query.count), &found, &size, nil, 0) == 0 {
                return Array(found.prefix(size / stride))
            }
            guard errno == ENOMEM else { return nil }
        }
        return nil
    }

    private static func row(_ info: kinfo_proc) -> TerminalInput.Row {
        let pid = info.kp_proc.p_pid, start = info.kp_proc.p_starttime
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        // The kernel says "running" of one that waits for its input too.
        let state: TerminalInput.Row.State = switch Int32(info.kp_proc.p_stat) {
        case SRUN, SSLEEP: .running
        case SZOMB: .ended
        default: .stopped
        }
        return TerminalInput.Row(
            pid: Int(pid), parent: Int(info.kp_eproc.e_ppid), uid: info.kp_eproc.e_ucred.cr_uid,
            group: Int(info.kp_eproc.e_pgid), foreground: Int(info.kp_eproc.e_tpgid), state: state,
            startedAt: Date(timeIntervalSince1970:
                TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000),
            arguments: ProcessIdentity.arguments(pid: Int(pid))?.arguments,
            commandName: withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            },
            file: length > 0 ? String(decoding: path.prefix(length), as: UTF8.self) : nil)
    }

    private static func held(by pid: pid_t) -> [Int32: TerminalInput.Descriptor]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        // A list as long as the room there was for it may have been cut.
        guard size > 0, Int(size) < list.count * stride else { return nil }
        var held: [Int32: TerminalInput.Descriptor] = [:]
        for each in list.prefix(Int(size) / stride) { held[each.proc_fd] = descriptor(each, of: pid) }
        return held
    }

    /// One descriptor, or nil for one that leads nowhere any more: closed
    /// since they were listed, or to a terminal that was taken away. Codex's
    /// server keeps the one it was started from open for good.
    private static func descriptor(_ each: proc_fdinfo, of pid: pid_t) -> TerminalInput.Descriptor? {
        func ask<Info>(_ flavor: Int32, for: Info.Type) -> Info? {
            withUnsafeTemporaryAllocation(of: Info.self, capacity: 1) { room in
                let size = Int32(MemoryLayout<Info>.size)
                return proc_pidfdinfo(pid, each.proc_fd, flavor, room.baseAddress, size) == size ? room[0] : nil
            }
        }
        switch Int32(each.proc_fdtype) {
        case PROX_FDTYPE_VNODE:
            errno = 0
            guard let info = ask(PROC_PIDFDVNODEPATHINFO, for: vnode_fdinfowithpath.self) else {
                // The system keeps some of a person's files from the
                // programs that may not see them (EPERM). They are files,
                // and no terminal is among them.
                return errno == EBADF || errno == ENOENT ? nil : TerminalInput.Descriptor(path: "")
            }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let flags = Int32(bitPattern: info.pfi.fi_openflags)
            return TerminalInput.Descriptor(path: path, reads: flags & FREAD != 0, writes: flags & FWRITE != 0)
        case PROX_FDTYPE_PIPE:
            let handle = ask(PROC_PIDFDPIPEINFO, for: pipe_fdinfo.self)?.pipeinfo.pipe_handle
            return TerminalInput.Descriptor(path: "pipe:" + (handle.map { String($0) } ?? ""))
        case PROX_FDTYPE_SOCKET:
            let socket = ask(PROC_PIDFDSOCKETINFO, for: socket_fdinfo.self)?.psi.soi_so
            return TerminalInput.Descriptor(path: "socket:" + (socket.map { String($0) } ?? ""))
        default:
            return TerminalInput.Descriptor(path: "")
        }
    }
}
