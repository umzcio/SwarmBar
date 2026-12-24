import Foundation
import Testing
@testable import SwarmBar

/// Where an answer or a reply is typed, against where a row's terminal is
/// shown. Anybody's terminal can be brought to the front. Only one that the
/// session's own agent is reading, and no other agent, is typed into.
struct TypingTargetTests {
    private typealias Made = MadeTerminal.Process

    private static let named: [AgentTool: String] = [
        .claudeCode: "claude", .codex: "codex", .grokBuild: "grok", .antigravity: "agy", .kimiCode: "kimi-code",
        .bearCode: "bearcode", .openCode: "opencode",
    ]
    private static let directory = URL(fileURLWithPath: "/work/app")

    private func target(
        _ tool: AgentTool, _ made: [Made], _ lookups: TerminalFocuser.SessionLookups, forAnswer: Bool = false
    ) -> TerminalFocuser.TypingTarget? {
        TerminalFocuser.typingTarget(
            forSession: UUID(), tool: tool, projectPath: Self.directory, forAnswer: forAnswer, lookups: lookups,
            kernel: MadeTerminal.kernel(made))
    }

    /// Whether the row's terminal can still be shown.
    private func isShown(_ tool: AgentTool, _ lookups: TerminalFocuser.SessionLookups) -> Bool {
        TerminalFocuser.tty(forSession: UUID(), tool: tool, projectPath: Self.directory, lookups: lookups) != nil
    }

    @Test func everyToolIsTypedIntoOnlyWhileItReadsItsTerminal() throws {
        for tool in AgentTool.allCases {
            let name = try #require(Self.named[tool]), agent = Made(pid: 700, args: name)
            let lookups = TerminalFocuser.SessionLookups.made(700, bound: 700)
            for forAnswer in [true, false] {
                #expect(target(tool, [agent], lookups, forAnswer: forAnswer) == .init(pid: 700, tty: "ttys002"), "\(tool)")
                var stopped = agent, behind = agent
                stopped.state = .stopped
                behind.foreground = 610
                let other = Made(pid: 710, args: tool == .claudeCode ? "codex" : "claude", foreground: 700)
                for (what, made) in [
                    ("suspended, and the shell has the terminal", [stopped]), ("in the background", [behind]),
                    ("beside another agent", [agent, other]), ("gone", []),
                ] {
                    #expect(target(tool, made, lookups, forAnswer: forAnswer) == nil, "\(tool), \(what)")
                }
            }
            #expect(isShown(tool, lookups), "\(tool)")
        }
    }

    /// One agent suspended with a second started after it, and one started
    /// by the other: an answer or a reply for either could be taken by the
    /// one the row does not show.
    @Test func neitherOfTwoAgentsOnOneTerminalIsTypedInto() {
        let suspended = [Made(pid: 700, args: "codex", state: .stopped), Made(pid: 710, args: "claude")]
        let nested = [Made(pid: 700, args: "codex", foreground: 700),
                      Made(pid: 710, args: "claude", parent: 700, group: 700, foreground: 700)]
        for made in [suspended, nested] {
            for forAnswer in [true, false] {
                #expect(target(.codex, made, .made(700), forAnswer: forAnswer) == nil)
                #expect(target(.claudeCode, made, .made(710), forAnswer: forAnswer) == nil)
            }
        }
    }

    /// A Kimi-family answer goes only to the process its own prompt came
    /// from, and a reply to the directory's when nothing better is known.
    @Test func aKimiAnswerNeedsItsOwnProcess() {
        let agent = Made(pid: 700, args: "kimi")
        #expect(target(.kimiCode, [agent], .made(700), forAnswer: true) == nil)
        #expect(target(.kimiCode, [agent], .made(700), forAnswer: false)?.pid == 700)
        #expect(target(.kimiCode, [agent], .made(900, bound: 700), forAnswer: true)?.pid == 700)
    }

    /// OpenCode's service and its language servers run in the project's
    /// directory too. Whichever is found, it is the agent they belong to
    /// that must be reading the terminal.
    @Test func whatIsFoundInADirectoryStandsForItsAgent() {
        let agent = Made(pid: 700, args: "opencode", foreground: 700)
        let worker = Made(pid: 710, args: "/x/opencode run /y/pyright.js --stdio", parent: 700, group: 700, foreground: 700, input: "pipe:1")
        let service = Made(pid: 720, args: "opencode serve --service", parent: 700, input: "/dev/null", terminal: nil)
        let made = [agent, worker, service]
        for found in [[700], [710, 700], [720, 710, 700], [720]] {
            let lookups = TerminalFocuser.SessionLookups(
                claudePid: { _ in nil }, grokPid: { _ in nil }, codexPid: { _ in nil }, antigravityPid: { _ in nil },
                directoryPids: { _, _ in found }, tty: { $0 == 720 ? nil : "ttys002" })
            // One with no terminal says nothing of where the session is.
            #expect((target(.openCode, made, lookups) != nil) == (found != [720]), "\(found)")
        }
        var stopped = agent
        stopped.state = .stopped
        #expect(target(.openCode, [stopped, worker, service], .made(720, 710, 700)) == nil)
    }

    /// Two sessions in one directory are still nobody's, on two terminals or
    /// on one.
    @Test func twoSessionsInADirectoryResolveToNeither() {
        let two = TerminalFocuser.SessionLookups.made(700, 800, ttys: [800: "ttys003"])
        let first = Made(pid: 700, args: "opencode"), second = Made(pid: 710, args: "opencode", foreground: 700)
        #expect(target(.openCode, [first], two) == nil)
        #expect(!isShown(.openCode, two))
        #expect(target(.openCode, [first, second], .made(700, 710)) == nil)
    }
}
