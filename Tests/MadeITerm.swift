import Foundation
import Testing
@testable import SwarmBar

/// iTerm2 with one session in it, made up. The scripts that ship run against
/// it in plain osascript, where only the words that address iTerm2 are
/// replaced. So what is read, what is checked, what is typed and in which
/// order is their own doing, and no application is driven.
final class MadeITerm: @unchecked Sendable {
    /// What the session holds, each time it is read. The last stays.
    var texts: [String]
    var rows = 60, columns = 100
    var isRunning = true
    /// The second of the day by the clock the scripts go by, and how many
    /// pass while the session is read and while something is typed.
    var second = 43_200, readingTakes = 0, typingTakes = 0
    /// Whether it stops answering once something was typed.
    var typingBreaks = false
    /// Called once a script that read the session has ended, for what goes on
    /// in the terminal meanwhile.
    var whenRead: () -> Void = {}

    /// What was typed, a string for each time, with what a write ends in.
    private(set) var typed: [String] = []
    private(set) var scripts: [String] = []

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("iterm-\(UUID().uuidString)")

    init(_ texts: String...) { self.texts = texts }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var iTerm: TerminalFocuser.ITerm {
        .init(isRunning: { self.isRunning }, run: { self.run($0, $1) })
    }

    private func run(_ shipped: String, _ arguments: [String]) -> String? {
        scripts.append(shipped)
        let text = folder.appendingPathComponent("text"), log = folder.appendingPathComponent("log")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data((texts.first ?? "").utf8).write(to: text)
            try Data().write(to: log)
        } catch {
            Issue.record(error)
            return nil
        }
        var script = shipped
        for (theirs, ours) in [
            ("tell application \"iTerm2\"", "tell me"), ("repeat with w in windows", "repeat with w in {1}"),
            ("repeat with t in tabs of w", "repeat with t in {1}"), ("repeat with s in sessions of t", "repeat with s in {1}"),
            ("(text of s)", "(my madeText())"), ("(rows of s)", "\(rows)"), ("(columns of s)", "\(columns)"),
            ("if tty of s is", "if \"\(MadeTerminal.device)\" is"), ("time of (current date)", "my madeSecond"),
        ] {
            script = script.replacingOccurrences(of: theirs, with: ours)
        }
        script = script.replacing(#/tell s to write text (.*) newline NO/#) { "my madeWrite(\($0.1), false)" }
            .replacing(#/tell s to write text (.*)/#) { "my madeWrite(\($0.1), true)" }
        // Whatever is left would go looking for the application.
        guard !script.contains("iTerm2"), !script.contains(#/\b(of|tell) s\b|\b(tabs|sessions) of\b|\bin windows\b/#),
              script.components(separatedBy: "tell me").count == 2
        else {
            Issue.record("a script says more to iTerm2 than this one understands: \(script)")
            return nil
        }
        let said = TerminalFocuser.ITerm.live.run("""
            property madeSecond : \(second)

            \(script)

            on madeText()
              do shell script "echo read >> '\(log.path)'"
              set my madeSecond to (my madeSecond) + \(readingTakes)
              return read (POSIX file "\(text.path)") as «class utf8»
            end madeText

            on madeWrite(typed, withReturn)
              set said to "typed"
              repeat with n in ((id of typed) as list)
                set said to said & " " & n
              end repeat
              if withReturn then set said to said & " 13"
              do shell script "echo " & said & " >> '\(log.path)'"
              set my madeSecond to (my madeSecond) + \(typingTakes)
              if \(typingBreaks) then error "Connection is invalid." number -609
            end madeWrite
            """, arguments)
        let done = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
        for line in done where line.hasPrefix("typed") {
            let scalars = line.split(separator: " ").dropFirst().compactMap { UInt32($0).flatMap(Unicode.Scalar.init) }
            typed.append(String(String.UnicodeScalarView(scalars)))
            second += typingTakes
        }
        if done.contains("read") {
            second += readingTakes
            if texts.count > 1 { texts.removeFirst() }
            whenRead()
        }
        return said
    }
}

/// A made-up terminal's processes, which may change while it is looked at.
final class MadeProcesses: @unchecked Sendable {
    var made: [MadeTerminal.Process]

    init(_ made: [MadeTerminal.Process]) { self.made = made }

    var kernel: TerminalInput.Kernel {
        .init(onTerminal: { MadeTerminal.kernel(self.made).onTerminal($0) },
              process: { MadeTerminal.kernel(self.made).process($0) },
              descriptors: { MadeTerminal.kernel(self.made).descriptors($0) })
    }
}
