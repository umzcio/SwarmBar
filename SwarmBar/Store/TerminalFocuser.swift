import AppKit
import Foundation

/// Focuses the terminal tab actually hosting a Claude Code session:
/// session id -> pid via the ~/.claude*/sessions process records,
/// pid -> tty via ps, tty -> tab by scripting iTerm2 or Terminal (only
/// when already running, so nothing gets launched). Falls back to opening
/// the project directory in a new Terminal window.
import os

/// Each step of a banner click, so a click that seems to do nothing can be
/// traced: `log show --predicate 'subsystem == "app.swarmbar.SwarmBar"'`.
enum FocusLog {
    nonisolated static let log = Logger(subsystem: "app.swarmbar.SwarmBar", category: "focus")
}

enum TerminalFocuser {
    nonisolated static func focus(sessionID: UUID, tool: AgentTool, projectPath: URL?) {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        let sessionTTY = tty(forSession: sessionID, tool: tool, projectPath: projectPath)
        FocusLog.log.notice("focus: path=\(projectPath?.path ?? "none", privacy: .public) tty=\(sessionTTY ?? "none", privacy: .public) frontmost=\(front, privacy: .public)")
        if let sessionTTY, focusRunningTerminal(device: "/dev/\(sessionTTY)") {
            FocusLog.log.notice("focus: done via iTerm2/Terminal tty match")
            return
        }
        // Nothing to focus: no live process for this session, so open the
        // project directory in a new window instead.
        //
        // `open -a` on a regular file hands the file to the terminal to
        // RUN, and the project path can be swapped for one after any check
        // made here. Project paths come from transcripts and hook payloads,
        // which are not trusted input, so the terminal is handed SwarmBar's
        // own launcher, never the path (see `launcherScript`).
        // Ghostty: by tty where it reports one (1.4+), otherwise by the
        // session's working directory.
        if ghosttyRunning() {
            let terminals = ghosttyTerminals()
            let target = ghosttyTarget(sessionTTY: sessionTTY, projectPath: projectPath, in: terminals)
            FocusLog.log.notice("focus: ghostty terminals=\(terminals.count) target=\(target?.id ?? "none", privacy: .public)")
            if let target {
                let result = runScript(ghosttyFocusScript(id: target.id)) ?? "nil (script failed)"
                FocusLog.log.notice("focus: ghostty script returned \(result, privacy: .public)")
                if result == "FOCUSED" {
                    bringForward(bundleID: ghosttyBundleID)
                    return
                }
            }
        } else {
            FocusLog.log.notice("focus: ghostty not running")
        }
        guard let path = projectPath?.path, isDirectory(path) else { return }
        // The terminal the user actually works in. Terminal.app only when
        // neither iTerm2 nor Ghostty is installed: falling back to it sent
        // people somewhere they do not work.
        switch preferredTerminal(iTermRunning: isRunning("iTerm2"), ghosttyInstalled: ghosttyInstalled()) {
        case .iTerm:
            guard let launcher = writeLauncher(directory: path) else { return }
            _ = run("/usr/bin/open", ["-a", "iTerm", launcher.path])
        case .ghostty:
            // Ghostty takes the path as the new shell's working directory,
            // which chdir sets, so a file there opens nothing.
            _ = runScript(ghosttyNewWindowScript(path: path))
            bringForward(bundleID: ghosttyBundleID)
        case .terminal:
            guard let launcher = writeLauncher(directory: path) else { return }
            _ = run("/usr/bin/open", ["-a", "Terminal", launcher.path])
        }
    }

    /// Brings a terminal to the front through LaunchServices, after its own
    /// script has already selected the right window, tab and split.
    ///
    /// The scripts end in AppleScript `activate`, which macOS 27 refuses when
    /// the request comes from a background app: SwarmBar is a menu bar app,
    /// so clicking a banner left the terminal selected but behind whatever
    /// the user was in, and the click looked like it did nothing. A
    /// LaunchServices open is honored from the same position, verified live
    /// from a background job with Ghostty behind Finder. It raises the app's
    /// key window, which is the one the script just selected.
    private nonisolated static func bringForward(bundleID: String) {
        _ = run("/usr/bin/open", ["-b", bundleID])
        Thread.sleep(forTimeInterval: 0.5)
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        FocusLog.log.notice("focus: brought \(bundleID, privacy: .public) forward, frontmost now \(front, privacy: .public)")
    }

    // MARK: - Ghostty

    enum PreferredTerminal: Equatable, Sendable { case iTerm, ghostty, terminal }

    struct GhosttyTerminal: Equatable, Sendable {
        let id: String
        let directory: String
        /// "/dev/ttysNNN" on Ghostty 1.4 and later, which added the property
        /// (ghostty-org/ghostty#11922); nil on 1.3.
        let tty: String?

        init(id: String, directory: String, tty: String? = nil) {
            self.id = id
            self.directory = directory
            self.tty = tty
        }
    }

    nonisolated static let ghosttyBundleID = "com.mitchellh.ghostty"

    nonisolated static func preferredTerminal(iTermRunning: Bool, ghosttyInstalled: Bool) -> PreferredTerminal {
        if iTermRunning { return .iTerm }
        return ghosttyInstalled ? .ghostty : .terminal
    }

    /// Trailing slashes and symlinks do not make two directories different.
    nonisolated static func normalizedDirectory(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The session's Ghostty terminal. By tty when Ghostty reports ttys
    /// (1.4+): exact, even with several terminals in one project, and a tty
    /// that matches none means the session is not in Ghostty at all, so a
    /// same-named directory does not stand in. Otherwise by working
    /// directory, where several in one project are all the right project and
    /// the first is focused; nothing is ever typed into it.
    nonisolated static func ghosttyTarget(
        sessionTTY: String?, projectPath: URL?, in terminals: [GhosttyTerminal]
    ) -> GhosttyTerminal? {
        if let sessionTTY, terminals.contains(where: { $0.tty != nil }) {
            return terminals.first { $0.tty == "/dev/\(sessionTTY)" }
        }
        guard let projectPath else { return nil }
        let want = normalizedDirectory(projectPath.path)
        return terminals.first { normalizedDirectory($0.directory) == want }
    }

    /// By bundle id rather than pgrep, which does not reliably match
    /// Ghostty's process name.
    nonisolated static func ghosttyRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: ghosttyBundleID).isEmpty
    }

    nonisolated static func ghosttyInstalled() -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: ghosttyBundleID) != nil
    }

    private nonisolated static func ghosttyTerminals() -> [GhosttyTerminal] {
        // `character id 9` rather than `tab`, which inside this tell block
        // means Ghostty's tab class, not the tab character.
        let script = """
        tell application "Ghostty"
          set out to ""
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in terminals of t
                -- tty exists from Ghostty 1.4; on 1.3 the lookup fails
                -- inside try and stays empty.
                set tt to ""
                try
                  set tt to (tty of s)
                end try
                set out to out & (id of s) & (character id 9) & tt & (character id 9) & (working directory of s) & linefeed
              end repeat
            end repeat
          end repeat
          return out
        end tell
        """
        return (run("/usr/bin/osascript", ["-e", script]) ?? "")
            .split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2,
                                       omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3, !parts[2].isEmpty else { return nil }
                return GhosttyTerminal(id: parts[0], directory: parts[2],
                                       tty: parts[1].isEmpty ? nil : parts[1])
            }
    }

    nonisolated static func ghosttyFocusScript(id: String) -> String {
        """
        tell application "Ghostty"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in terminals of t
                if (id of s) is "\(AppleScriptLiteral.escape(id))" then
                  focus s
                  activate
                  return "FOCUSED"
                end if
              end repeat
            end repeat
          end repeat
          return "MISS"
        end tell
        """
    }

    nonisolated static func ghosttyNewWindowScript(path: String) -> String {
        """
        tell application "Ghostty"
          set cfg to new surface configuration
          set initial working directory of cfg to "\(AppleScriptLiteral.escape(path))"
          new window with configuration cfg
          activate
        end tell
        """
    }

    /// Every split in the frontmost window's selected tab.
    private nonisolated static func ghosttyVisibleTerminals() -> [GhosttyTerminal] {
        let script = """
        tell application "Ghostty"
          if (count of windows) is 0 then return ""
          set out to ""
          repeat with s in terminals of (selected tab of front window)
            set tt to ""
            try
              set tt to (tty of s)
            end try
            set out to out & tt & (character id 9) & (working directory of s) & linefeed
          end repeat
          return out
        end tell
        """
        return (run("/usr/bin/osascript", ["-e", script]) ?? "")
            .split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1,
                                       omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, !parts[1].isEmpty else { return nil }
                return GhosttyTerminal(id: "", directory: parts[1], tty: parts[0].isEmpty ? nil : parts[0])
            }
    }

    // MARK: - Opening a project directory

    /// Where the launchers below are written: owner-only, inside SwarmBar's
    /// own Application Support folder, which no agent's sandbox can write.
    nonisolated static var launcherDirectory: URL {
        HookToken.directory.appendingPathComponent("open")
    }

    /// A shell script that opens the user's shell in `directory`, which is
    /// what `open -a <terminal>` is given instead of the directory itself.
    ///
    /// Handing the terminal the project path left a gap: SwarmBar checked
    /// that it was a directory, and `open` and then the terminal resolved
    /// it again, and a terminal handed a regular file RUNS it. A process
    /// able to rename entries there (an agent confined to its workspace,
    /// with the recorded directory inside it) could swap an executable in
    /// between the check and the open, and the terminal ran it as the user.
    /// No check made here can bind what another process resolves later, and
    /// `open` standardizes the path it is given, so no spelling of it can
    /// either. Now the terminal runs this script, from a folder only the
    /// user's own unconfined processes can write, and the script's `cd` is
    /// the only thing that ever resolves the project path: a file there
    /// fails it, the script exits, and nothing else runs.
    ///
    /// /bin/sh reads it whatever the user's shell is, and the path is one
    /// single-quoted word, so nothing in it is ever read as shell.
    nonisolated static func launcherScript(directory: String) -> String {
        """
        #!/bin/sh
        # Written by SwarmBar to open a shell in a project directory.
        cd -- \(shellQuoted(directory)) || exit 1
        exec "${SHELL:-/bin/zsh}" -l

        """
    }

    /// Writes a fresh launcher for `directory` into `folder` and returns it,
    /// or nil when the folder is not SwarmBar's own. Launchers older than a
    /// few minutes are removed first; the terminal reads one within
    /// seconds of the open.
    nonisolated static func writeLauncher(directory: String, in folder: URL = launcherDirectory) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { return nil }
        let stale = Date.now.addingTimeInterval(-600)
        for old in (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where old.pathExtension == "command" {
            let modified = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < stale { try? fm.removeItem(at: old) }
        }
        let launcher = folder.appendingPathComponent("open-\(UUID().uuidString).command")
        let fd = open(launcher.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o700)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(launcherScript(directory: directory).utf8))
            try handle.close()
        } catch {
            try? fm.removeItem(at: launcher)
            return nil
        }
        return launcher
    }

    nonisolated static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    /// The iTerm2 script that writes `keys` to the session on `tty`, whose
    /// screen was looked at at `lookedAt` (see `clockHandlers`). Pure, so the
    /// emitted script can be asserted without driving a terminal.
    nonisolated static func keyScript(tty: String, keys: [String], lookedAt: Int) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "/dev/\(tty)" then
                  \(keyWrites(keys, lookedAt: "\(lookedAt)"))
                  return "SENT"
                end if
              end repeat
            end repeat
          end repeat
          return "MISS"
        end tell

        \(clockHandlers)
        """
    }

    /// One write for each key, and none of them late. "\n" is Enter, since
    /// iTerm2 ends what it is told to write with a carriage return, "UP" and
    /// "DOWN" are the arrow keys, and anything else is written without a
    /// newline.
    private nonisolated static func keyWrites(_ keys: [String], lookedAt: String) -> String {
        keys.enumerated().map { index, key in
            let write = switch key {
            case "\n":   "tell s to write text \"\""
            case "UP":   "tell s to write text ((character id 27) & \"[A\") newline NO"
            case "DOWN": "tell s to write text ((character id 27) & \"[B\") newline NO"
            case "ESC":  "tell s to write text (character id 27) newline NO"
            // Escaped so a key carrying a quote or backslash cannot end the
            // literal early and change the script. Digits and the fixed
            // tokens above are unaffected, so existing behavior is identical.
            default:     "tell s to write text \"\(AppleScriptLiteral.escape(key))\" newline NO"
            }
            return (index == 0 ? [] : ["delay 0.08"])
                + ["if my isLate(\(lookedAt)) then return \"\(index == 0 ? "LATE" : "UNSURE")\"", write]
        }.joined().joined(separator: "\n          ")
    }

    /// The clock of every script that types, and the rule it is there for:
    /// nothing is typed more than two seconds after the look at the screen
    /// it rests on.
    ///
    /// Between the two a script can be held up, by a long history to hand
    /// over, a Mac with no time for it, or one that goes to sleep. Whoever
    /// sees nothing happen answers in the terminal, and the key that came
    /// after all went into whatever the agent asked next, which nobody had
    /// read. The time of a look is the second of the day at which it began,
    /// by the same clock wherever it is asked. That counts whole seconds, so
    /// it can be nearly three, and at midnight it starts again, when one
    /// answer may go to the terminal instead.
    nonisolated static let clockHandlers = """
        on secondOfDay()
          return time of (current date)
        end secondOfDay

        on isLate(lookedAt)
          set passed to (my secondOfDay()) - lookedAt
          return passed < 0 or passed > 2
        end isLate
        """

    // MARK: - Reading the screen

    /// A terminal as it was drawn when it was looked at.
    struct Screen: Equatable, Sendable {
        /// Its rows, and nothing that has scrolled away above them.
        let text: String
        let columns: Int
        /// When that was, for whatever is typed on the strength of it (see
        /// `clockHandlers`).
        let lookedAt: Int
    }

    /// What the terminal on `tty` shows, and how wide it is, read in one
    /// script. Nil without iTerm2, or for a screen with nothing on it.
    nonisolated static func screen(tty: String, in iTerm: ITerm = .live) -> Screen? {
        guard iTerm.isRunning() else { return nil }
        return iTerm.run(screenScript, ["/dev/\(tty)"]).flatMap(screen(fromScript:))
    }

    /// The reading half: the width and the time of the look, a line each,
    /// and the screen exactly as it came, which a prompt's rows are compared
    /// with. osascript ends what it prints with a line break of its own.
    nonisolated static func screen(fromScript output: String) -> Screen? {
        var rest = output.unicodeScalars[...]
        func number() -> Int? {
            guard let end = rest.firstIndex(of: "\n") else { return nil }
            defer { rest = rest[rest.index(after: end)...] }
            return Int(String(rest[..<end]))
        }
        guard let columns = number(), columns > 0, let lookedAt = number(), lookedAt >= 0 else { return nil }
        let text = String(rest.dropLast())
        return text.isEmpty ? nil : Screen(text: text, columns: columns, lookedAt: lookedAt)
    }

    /// The script `screen(tty:)` runs. Its one argument is the tty device.
    /// Where the screen cannot be told from what is above it, all of it is
    /// handed over: that can only refuse more, and the row of a prompt on it
    /// still says that somebody is asked.
    nonisolated static let screenScript = """
        on run argv
          set wantedDevice to item 1 of argv
          tell application "iTerm2"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is wantedDevice then
                    set lookedAt to my secondOfDay()
                    set allText to (text of s)
                    set rowCount to (rows of s)
                    set columnCount to (columns of s)
                    return my drawn(allText, rowCount, columnCount, lookedAt)
                  end if
                end repeat
              end repeat
            end repeat
            return ""
          end tell
        end run

        \(clockHandlers)

        on drawn(allText, rowCount, columnCount, lookedAt)
          set screenText to my visibleText(allText, rowCount)
          if screenText is missing value then set screenText to allText
          return (columnCount as text) & linefeed & lookedAt & linefeed & screenText
        end drawn

        \(screenHandlers)
        """

    /// The AppleScript handler every reader here cuts a terminal's text to
    /// its screen with.
    ///
    /// `text of` an iTerm2 session is all the terminal holds, history
    /// included, whatever its dictionary says. A prompt answered an hour ago
    /// can still be in there. Taken for the screen, its title is a second
    /// one, which refuses every answer, and its marked option a selector,
    /// which refuses every reply. The screen is the last `rowCount` rows, as
    /// many as the terminal shows. A line the terminal wrapped is one row
    /// here and several there, so a little history can stay on top. That
    /// only ever refuses more.
    ///
    /// They are counted from the end, so that a long history costs nothing
    /// between the reading and the keys. AppleScript also ends a paragraph at
    /// U+2029, which ends no row, so where one is near there is no screen
    /// (`missing value`): cut too short, it would hide what stands on top.
    /// The text is searched for one, and never turned into numbers whole,
    /// which takes the square of its length (see `rowHandlers`). The search
    /// is told to ignore marks, or it passes over one that has a mark behind
    /// it, where a paragraph ends all the same.
    nonisolated static let screenHandlers = """
        on visibleText(allText, rowCount)
          if rowCount < 1 then return missing value
          -- The rows, the one above them, and what follows the last break.
          set startOfEnd to -(rowCount + 2)
          try
            set allText to text from paragraph startOfEnd to paragraph -1 of allText
          end try
          set lastRow to count of paragraphs of allText
          if lastRow is 0 then return missing value
          if lastRow > 1 and (length of paragraph lastRow of allText) is 0 then set lastRow to lastRow - 1
          set firstRow to lastRow - rowCount + 1
          if firstRow < 1 then set firstRow to 1
          set rowBefore to firstRow - 1
          if rowBefore < 1 then set rowBefore to 1
          set savedDelimiters to AppleScript's text item delimiters
          ignoring diacriticals
            set AppleScript's text item delimiters to character id 8233
            set pieces to count of text items of (text from paragraph rowBefore to paragraph lastRow of allText)
          end ignoring
          set AppleScript's text item delimiters to savedDelimiters
          if pieces > 1 then return missing value
          return text from paragraph firstRow to paragraph lastRow of allText
        end visibleText
        """

    /// How the scripts that type look at a row, however long it is.
    ///
    /// iTerm2 hands a line the terminal wrapped over as one row, so a file
    /// without line breaks printed before the agent started, or an address
    /// the agent wrote, is a row of a hundred thousand characters. To turn a
    /// text into numbers, or take the blanks off its ends one by one, takes
    /// AppleScript the square of its length. One such row on the screen, or
    /// just above it, put seconds and then minutes between the reading and
    /// the keys, and they went in all the same, into the prompt that was
    /// there by then.
    ///
    /// A row past 4,000 characters, more than any terminal is wide, is one
    /// that was wrapped, and no row of a prompt. All that is asked of it is
    /// what it opens with. So its start stands for it, and a mark that is no
    /// blank, lest the start of it be trimmed into a row it is not. Where
    /// half of that is blank there is no telling what it opens with, and
    /// `missing value` has to refuse. A row's characters are counted once and
    /// gone through in a script object, since anywhere else each look at one
    /// goes through the whole list.
    nonisolated static let rowHandlers = """
        on rowStart(t, blanks)
          try
            set start to text 1 thru 4000 of t
          on error
            return t
          end try
          if (length of (my trimmed(text 1 thru 2000 of start, blanks, ""))) is 0 then return missing value
          return start & "…"
        end rowStart

        on trimmed(t, atStart, atEnd)
          script held
            property all : missing value
          end script
          set held's all to characters of t
          set i to 1
          set j to count of held's all
          repeat while i is less than or equal to j and atStart contains (item i of held's all)
            set i to i + 1
          end repeat
          repeat while j is greater than or equal to i and atEnd contains (item j of held's all)
            set j to j - 1
          end repeat
          if i > j then return ""
          return text i thru j of t
        end trimmed
        """

    /// How a script that types ended.
    enum PressOutcome: Equatable, Sendable {
        /// The keys were written to a terminal that still showed what they
        /// were to answer.
        case sent
        /// The screen changed between reading and writing, so nothing was sent.
        case promptChanged
        /// By the time they could go the screen had been read too long ago to
        /// say what they would answer, so nothing was sent.
        case tooLate
        /// No live tty, or iTerm2 is not running. Nothing was sent.
        case noTerminal
        /// It broke off among the keys, so some of them may have been sent.
        case unsure
    }

    // MARK: - Answering the prompt on the screen

    /// Presses the keys that answer the prompt `answer` was read from, if
    /// the terminal on `tty` still ends in it (`PromptScreen.stillShows`).
    ///
    /// The read and the keys are one script, so nothing can come between
    /// them that a second script would let in. Confirming an option's label
    /// there said nothing: every gate of a tool carries the same ones, and a
    /// subagent's, or the next in line, took the answer meant for the one on
    /// the row. A Codex hotkey did not even look.
    nonisolated static func press(_ answer: PromptAnswer, tty: String, in iTerm: ITerm = .live) -> PressOutcome {
        guard let script = promptScript(keys: answer.keys) else { return .promptChanged }
        guard iTerm.isRunning() else { return .noTerminal }
        return pressOutcome(iTerm.run(script, promptArguments(answer, tty: tty)))
    }

    private nonisolated static func pressOutcome(_ said: String?) -> PressOutcome {
        switch said?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "SENT":    .sent
        case "CHANGED": .promptChanged
        case "LATE":    .tooLate
        case "UNSURE":  .unsure
        default:        .noTerminal
        }
    }

    /// The arguments of `promptScript`: the tty device, how many rows,
    /// openings of the row above and openings on the screen there are, and
    /// then all of those.
    nonisolated static func promptArguments(_ answer: PromptAnswer, tty: String) -> [String] {
        let lists = [answer.rows, answer.notAbove, answer.once]
        return ["/dev/\(tty)"] + lists.map { String($0.count) } + lists.joined()
    }

    /// The script `press` runs, or nil for keys that answer no prompt. The
    /// prompt's rows were read off the terminal, so they are whatever the
    /// agent printed, and they reach the script as arguments and never as
    /// part of its source. The keys in it are fixed tokens.
    nonisolated static func promptScript(keys: [String]) -> String? {
        guard !keys.isEmpty, keys.allSatisfy(["UP", "DOWN", "ESC", "\n", "y"].contains) else { return nil }
        return """
            on run argv
              set wantedDevice to item 1 of argv
              set wanted to my wantedPrompt(argv)
              tell application "iTerm2"
                repeat with w in windows
                  repeat with t in tabs of w
                    repeat with s in sessions of t
                      if tty of s is wantedDevice then
                        set lookedAt to my secondOfDay()
                        set allText to (text of s)
                        set rowCount to (rows of s)
                        if not my promptStillShown(allText, rowCount, wanted, lookedAt) then
                          if my isLate(lookedAt) then return "LATE"
                          return "CHANGED"
                        end if
                        try
                          \(keyWrites(keys, lookedAt: "lookedAt"))
                        on error
                          return "UNSURE"
                        end try
                        return "SENT"
                      end if
                    end repeat
                  end repeat
                end repeat
                return "MISS"
              end tell
            end run

            \(clockHandlers)

            \(screenHandlers)

            \(promptHandlers)
            """
    }

    /// `PromptScreen.stillShows` in AppleScript, which it must mean exactly,
    /// or refuse.
    ///
    /// AppleScript compares texts as a person reads them. Told to consider
    /// all it can, it still finds two rows equal that differ in a hidden
    /// character, in how an accent is composed or in the width of a letter,
    /// and any of those makes another command. So no text is compared here,
    /// only the numbers of its scalars (`id of`), and what is wanted is
    /// turned into those before the screen is read, to have as little as
    /// possible between the reading and the keys. Rows are cut first
    /// (`rowHandlers`), which changes no answer while nothing wanted is
    /// longer than half of what is kept, and it gives up once its keys would
    /// be late.
    nonisolated static let promptHandlers = """
        on wantedPrompt(argv)
          set lastRow to 4 + (item 2 of argv as integer)
          set lastEdge to lastRow + (item 3 of argv as integer)
          set lastTitle to lastEdge + (item 4 of argv as integer)
          return {my idsOfEach(argv, 5, lastRow), my idsOfEach(argv, lastRow + 1, lastEdge), my idsOfEach(argv, lastEdge + 1, lastTitle)}
        end wantedPrompt

        on promptStillShown(allText, rowCount, wanted, lookedAt)
          set {wantedRows, notAbove, openings} to wanted
          repeat with piece in wantedRows & notAbove & openings
            set theIds to contents of piece
            if (count of theIds) > 2000 then return false
          end repeat
          set screenText to my visibleText(allText, rowCount)
          if screenText is missing value then return false
          set shownRows to {}
          repeat with para in paragraphs of screenText
            if my isLate(lookedAt) then return false
            set rowIds to my trimmedIds(contents of para)
            if rowIds is missing value then return false
            set end of shownRows to rowIds
          end repeat
          set total to count of shownRows
          repeat while total > 0 and item total of shownRows is {}
            set total to total - 1
          end repeat
          set wantedCount to count of wantedRows
          if wantedCount is 0 or total < wantedCount then return false
          set rowsAbove to total - wantedCount
          repeat with i from 1 to wantedCount
            if item (rowsAbove + i) of shownRows is not item i of wantedRows then return false
          end repeat
          if rowsAbove > 0 and my opensWithOne(item rowsAbove of shownRows, notAbove) then return false
          if (count of openings) is 0 then return true
          set seen to 0
          repeat with i from 1 to total
            if my opensWithOne(item i of shownRows, openings) then set seen to seen + 1
          end repeat
          return seen is 1
        end promptStillShown

        on idsOfEach(values, firstItem, lastItem)
          set found to {}
          repeat with i from firstItem to lastItem
            set end of found to (id of (item i of values)) as list
          end repeat
          return found
        end idsOfEach

        on trimmedIds(t)
          script held
            property ids : missing value
          end script
          set t to my rowStart(t, " ")
          if t is missing value then return missing value
          set held's ids to (id of t) as list
          set i to count of held's ids
          repeat while i > 0 and {32, 9} contains item i of held's ids
            set i to i - 1
          end repeat
          if i is 0 then return {}
          return items 1 thru i of held's ids
        end trimmedIds

        on opensWithOne(rowIds, openings)
          script held
            property ids : missing value
          end script
          set held's ids to rowIds
          set lastId to count of rowIds
          set i to 1
          repeat while i is less than or equal to lastId and item i of held's ids is 32
            set i to i + 1
          end repeat
          repeat with opening in openings
            set wanted to contents of opening
            if (count of wanted) is 0 then return true
            set lastItem to i + (count of wanted) - 1
            if lastItem is less than or equal to lastId and items i thru lastItem of rowIds is wanted then return true
          end repeat
          return false
        end opensWithOne

        \(rowHandlers)
        """

    /// Presses `number` in the Kimi-family prompt on `tty` only if the
    /// option drawn at `number` still carries `expectedLabel`. Read and write
    /// happen in one script so the prompt cannot advance in between: two
    /// round trips left a window in which a digit could land in a different
    /// selector.
    ///
    /// `expectedBlock` is the prompt's panel as KimiAnswerCheck read it,
    /// header to key hint: the same read must still show it at the bottom
    /// of the screen, so the digit lands in the request the row showed and
    /// not in another drawn since. For the same reason it does not go in
    /// late (`clockHandlers`).
    nonisolated static func answerNumbered(
        tty: String, number: Int, expectedLabel: String, expectedBlock: String, in iTerm: ITerm = .live
    ) -> PressOutcome {
        guard !expectedBlock.isEmpty, iTerm.isRunning() else { return .noTerminal }
        return pressOutcome(iTerm.run(
            numberedAnswerScript(number: number), ["/dev/\(tty)", expectedLabel, expectedBlock]))
    }

    // MARK: - Inline reply

    enum ReplyOutcome: Equatable {
        /// The paste was seen in the composer and Enter was sent.
        case sent
        /// The paste did not appear on screen, so Enter was NOT sent. The
        /// text may be partially there; the user finishes at the terminal.
        case pasteNotVisible
        /// The terminal shows a selector or a permission dialog, which
        /// takes arrows and Enter rather than text. Enter would confirm
        /// whatever option the cursor sits on, so it was NOT sent, and
        /// nothing was pasted when the selector was there beforehand.
        case selectorShown
        /// The session's agent is not known to be the one that takes what is
        /// typed at its terminal (`TerminalInput`), or is no longer, since the
        /// last look at it was too long ago. The shell a suspended one leaves
        /// there would run the reply as a command. Nothing was typed, or
        /// nothing after the paste.
        case elsewhere(pasted: Bool)
        /// No live tty, or iTerm2 is not running.
        case noTerminal
    }

    /// The iTerm2 script that pastes `text` into the session on `tty`, whose
    /// screen was looked at at `lookedAt` (see `clockHandlers`). Pure, so the
    /// emitted script can be asserted without driving a terminal.
    ///
    /// Uses bracketed paste (ESC[200~ ... ESC[201~) rather than typing: a TUI
    /// that supports it takes the whole payload as literal content, so
    /// embedded newlines land as line breaks instead of submitting the prompt
    /// at the first one. This is a terminal-level protocol, so it is the same
    /// mechanism for every tool rather than six per-app newline conventions.
    ///
    /// Deliberately contains NO submit. Pasting and pressing Enter are
    /// separate steps so the paste can be verified on screen in between.
    ///
    /// The text goes through `RemoteAnswerPlan.pasteText` first, the remote
    /// path's rule: C0 controls other than newline and tab, and DEL, are
    /// removed. An ESC in the reply (pasted into the composer from a page
    /// that put one on the clipboard, where it does not show) could
    /// otherwise close the bracketed paste early with its own "[201~" and
    /// turn the rest of the reply into keystrokes. The two markers here are
    /// the only ESCs this script ever writes.
    nonisolated static func pasteScript(tty: String, text: String, lookedAt: Int) -> String {
        let payload = AppleScriptLiteral.expression(RemoteAnswerPlan.pasteText(text))
        return """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "/dev/\(AppleScriptLiteral.escape(tty))" then
                  set payload to \(payload)
                  if my isLate(\(lookedAt)) then return "LATE"
                  tell s to write text ((character id 27) & "[200~" & payload & (character id 27) & "[201~") newline NO
                  return "SENT"
                end if
              end repeat
            end repeat
          end repeat
          return "MISS"
        end tell

        \(clockHandlers)
        """
    }

    /// Pastes `text` into the session's composer, confirms it actually landed
    /// by reading the screen back, and only then submits. Never presses Enter
    /// on text it could not see: a half-delivered prompt left sitting in the
    /// composer is recoverable, a half-delivered prompt that was submitted is
    /// not. See `deliverReply` for the checks.
    nonisolated static func sendReply(
        sessionID: UUID, tool: AgentTool, projectPath: URL?, text raw: String,
        lookups: SessionLookups = .live, kernel: TerminalInput.Kernel = .live, in iTerm: ITerm = .live
    ) -> ReplyOutcome {
        // What lands is the filtered text, so the probe is taken from it too.
        let text = RemoteAnswerPlan.pasteText(raw)
        guard iTerm.isRunning() else { return .noTerminal }
        guard let target = typingTarget(
            forSession: sessionID, tool: tool, projectPath: projectPath, forAnswer: false, lookups: lookups,
            kernel: kernel)
        else {
            // Which of the two it is only changes what the person is told.
            return tty(forSession: sessionID, tool: tool, projectPath: projectPath, lookups: lookups) == nil
                ? .noTerminal : .elsewhere(pasted: false)
        }
        return deliverReply(
            text: text,
            readScreen: { screen(tty: target.tty, in: iTerm) },
            takesKeys: { takesKeys(target, of: tool, kernel: kernel) },
            paste: { pressOutcome(iTerm.run(pasteScript(tty: target.tty, text: text, lookedAt: $0), [])) },
            pressEnter: { pressOutcome(iTerm.run(keyScript(tty: target.tty, keys: ["\n"], lookedAt: $0), [])) })
    }

    /// `sendReply`'s steps with the terminal taken out, so their order and
    /// every refusal can be tested: read the screen, paste, read it again,
    /// and only then press Enter.
    ///
    /// The screen is read BEFORE the paste as well, for two reasons. A
    /// selector or a permission dialog takes arrows and Enter, not text: a
    /// pasted digit could pick an option, and Enter confirms whatever the
    /// cursor sits on, so nothing is pasted while one is up. And a short
    /// reply ("main", "yes", an option's own label) is usually on screen
    /// already, so its mere presence afterwards proved nothing: a paste the
    /// TUI threw away passed, and Enter went in. The probe now has to occur
    /// more often after the paste than before it, as on the remote path.
    ///
    /// Who takes what is typed is asked right before each of the two scripts
    /// that type. Neither of them reads the screen itself, so each is told
    /// when the look it rests on was taken, and comes to nothing when it is
    /// late.
    nonisolated static func deliverReply(
        text: String,
        readScreen: () -> Screen?,
        takesKeys: () -> Bool,
        paste: (_ lookedAt: Int) -> PressOutcome,
        pressEnter: (_ lookedAt: Int) -> PressOutcome
    ) -> ReplyOutcome {
        // A distinctive slice of the reply is enough, and the last line is
        // what sits nearest the cursor.
        guard let probe = verificationProbe(for: text) else { return .pasteNotVisible }
        guard let before = readScreen() else { return .noTerminal }
        guard !showsSelector(before.text) else { return .selectorShown }
        let seen = RemoteAnswerPlan.occurrences(of: probe, in: before.text)
        guard takesKeys() else { return .elsewhere(pasted: false) }
        switch paste(before.lookedAt) {
        case .sent: break
        case .tooLate: return .elsewhere(pasted: false)
        case .promptChanged, .noTerminal, .unsure: return .noTerminal
        }

        // From here the text may be in the composer, so every refusal
        // leaves it there unsent rather than submitting it.
        guard let after = readScreen(),
              RemoteAnswerPlan.occurrences(of: probe, in: after.text) > seen
        else { return .pasteNotVisible }
        guard !showsSelector(after.text, typed: text) else { return .selectorShown }
        guard takesKeys() else { return .elsewhere(pasted: true) }
        switch pressEnter(after.lookedAt) {
        case .sent: return .sent
        case .tooLate: return .elsewhere(pasted: true)
        case .promptChanged, .noTerminal, .unsure: return .pasteNotVisible
        }
    }

    /// Whether the screen shows a selector or a permission dialog rather
    /// than a composer: a highlighted option line ("❯ 1. Yes", "> 1.
    /// Approve", Grok's "2 (●) Yes, proceed"), or a key hint for arrows as
    /// the last line (Kimi's "↑/↓ select", agy's "↑/↓ Navigate"). Prose
    /// with a numbered list has neither. Deliberately broad, broader than the
    /// readers a prompt is answered by, which want exactly one marked line:
    /// here a second one drawn by the agent must not make a real selector
    /// read as a composer.
    ///
    /// `typed` is the reply just pasted. A composer draws it after its own
    /// prompt marker, so a reply that opens "1. rebase first" reads as a
    /// highlighted option; a marked line that is one of the reply's own
    /// lines is the composer, not a selector.
    nonisolated static func showsSelector(_ screen: String, typed: String = "") -> Bool {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let typedLines = Set(typed.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
        if let last = lines.last(where: { !$0.isEmpty }), last.hasPrefix("↑/↓"),
           !typedLines.contains(last) {
            return true
        }
        let edges = CharacterSet(charactersIn: "\u{2502}\u{2503}\u{258F}").union(.whitespaces)
        return lines.contains { raw in
            let line = raw.trimmingCharacters(in: edges)
            if let radio = TuiPromptLayout.radioOption(line) {
                return radio.marked && !typedLines.contains(line)
            }
            guard let first = line.unicodeScalars.first,
                  TuiPromptLayout.cursorMarkers.contains(first)
            else { return false }
            let option = line.trimmingCharacters(in: TuiPromptLayout.cursorMarkers.union(.whitespaces))
            guard let dot = option.firstIndex(of: "."),
                  let number = Int(option[option.startIndex..<dot]), (1...9).contains(number),
                  !option[option.index(after: dot)...].trimmingCharacters(in: .whitespaces).isEmpty
            else { return false }
            return !typedLines.contains(option)
        }
    }

    /// A slice of the reply to look for on screen. The composer may wrap or
    /// re-indent long text, so match a short run from the final line rather
    /// than the whole payload.
    nonisolated static func verificationProbe(for text: String) -> String? {
        let lastLine = text
            .components(separatedBy: "\n")
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let trimmed = lastLine?.trimmingCharacters(in: .whitespaces),
              !trimmed.isEmpty
        else { return nil }
        return String(trimmed.suffix(24))
    }

    /// The script `answerNumbered` runs. Pure, so what reaches osascript can
    /// be asserted without driving a terminal.
    ///
    /// The label is read off the terminal, so it is whatever the agent
    /// printed, and it never becomes part of the script's source: it arrives
    /// as an argument, with the tty, and is only ever compared as data. An
    /// escaper that misses one quote is a way into the script; an argument
    /// has no quotes to miss. The digit is the only interpolated value, and
    /// it is a number SwarmBar chose.
    ///
    /// Arguments: 1 is the tty device ("/dev/ttys004"), 2 the label, 3 the
    /// prompt's panel as it was read (see `answerNumbered`).
    ///
    /// The label is confirmed AT the digit, on the bottom-most line drawn
    /// as that option, and with case. Finding it anywhere on screen proved
    /// nothing: the prompt can be answered at the terminal and redrawn with
    /// the same label at another number, and the label also shows in the
    /// command echo and in the agent's prose, so a stale digit passed.
    /// Every Kimi prompt carries the same labels, so the panel is confirmed
    /// too, in the same read, as the last one on screen.
    nonisolated static func numberedAnswerScript(number: Int) -> String {
        """
        on run argv
          set wantedDevice to item 1 of argv
          set wantedLabel to item 2 of argv
          set wantedBlock to item 3 of argv
          tell application "iTerm2"
            repeat with w in windows
              repeat with t in tabs of w
                repeat with s in sessions of t
                  if tty of s is wantedDevice then
                    set lookedAt to my secondOfDay()
                    set allText to (text of s)
                    set rowCount to (rows of s)
                    set screenText to my visibleText(allText, rowCount)
                    if screenText is missing value then return "CHANGED"
                    set shownLabel to my optionLabelAt(screenText, "\(number).")
                    considering case
                      set stillThere to (shownLabel is wantedLabel) and my blockStillAtBottom(screenText, wantedBlock)
                    end considering
                    if stillThere then
                      if my isLate(lookedAt) then return "LATE"
                      try
                        tell s to write text "\(number)" newline NO
                      on error
                        return "UNSURE"
                      end try
                      return "SENT"
                    else
                      return "CHANGED"
                    end if
                  end if
                end repeat
              end repeat
            end repeat
            return "MISS"
          end tell
        end run

        \(clockHandlers)

        \(screenHandlers)

        \(optionLineHandlers)
        """
    }

    /// AppleScript handlers that read an option's label off the screen the
    /// way `TuiPromptLayout.options` reads it: each line trimmed of cursor
    /// markers, box edges and spaces, and the label being what follows
    /// "N." on the LAST such line, which is the selector's, since it is
    /// drawn at the bottom. `missing value` when no line opens with "N.".
    /// `blockStillAtBottom` is the panel check the digit script makes (see
    /// `answerNumbered`): the lines, right-trimmed as KimiAnswerCheck trims
    /// them, contain the panel whole, and nothing after its last copy
    /// opens with "N.". Shared by the script and by the tests that run these
    /// handlers on fixture screens, so what is tested is the source that
    /// ships.
    nonisolated static let optionLineHandlers = """
        on optionLabelAt(screenText, wantedPrefix)
          set edges to "▶►>❯›➜│┃▏ " & tab
          set found to missing value
          considering case
            repeat with para in paragraphs of screenText
              set lineText to my rowStart(contents of para, edges)
              if lineText is missing value then return missing value
              set lineText to my trimmed(lineText, edges, edges)
              if lineText starts with wantedPrefix then
                if (count of lineText) > (count of wantedPrefix) then
                  set found to my trimmed(text ((count of wantedPrefix) + 1) thru -1 of lineText, " " & tab, " " & tab)
                else
                  set found to ""
                end if
              end if
            end repeat
          end considering
          return found
        end optionLabelAt

        on blockStillAtBottom(screenText, wantedBlock)
          if (count of wantedBlock) is 0 then return false
          set edges to "▶►>❯›➜│┃▏ " & tab
          considering case
            repeat with para in paragraphs of wantedBlock
              if (length of para) > 2000 then return false
            end repeat
            set kept to {}
            repeat with para in paragraphs of screenText
              set lineText to my rowStart(contents of para, edges)
              if lineText is missing value then return false
              set end of kept to my trimmed(lineText, "", " " & tab)
            end repeat
            set savedDelimiters to AppleScript's text item delimiters
            set AppleScript's text item delimiters to linefeed
            set shownText to linefeed & (kept as text) & linefeed
            set AppleScript's text item delimiters to (linefeed & wantedBlock & linefeed)
            set pieces to text items of shownText
            set AppleScript's text item delimiters to savedDelimiters
            if (count of pieces) < 2 then return false
            repeat with para in paragraphs of (last item of pieces)
              set lineText to my trimmed(contents of para, edges, edges)
              if (count of lineText) > 1 then
                if "123456789" contains (character 1 of lineText) and (character 2 of lineText) is "." then return false
              end if
            end repeat
          end considering
          return true
        end blockStillAtBottom

        \(rowHandlers)
        """

    // MARK: - Is the user already looking at it

    /// Whether a banner for this session would only repeat what is on
    /// screen. True only when the session's own terminal sits in the current
    /// tab of the frontmost iTerm2 window (a split pane in that tab counts),
    /// and the user is evidently there: input within the last minute and the
    /// screen unlocked. Every doubt falls back to notifying, since a missed
    /// prompt costs more than a redundant banner.
    nonisolated static func shouldSkipBanner(
        sessionTTY: String?, frontmostIsITerm: Bool, visibleTTYs: [String],
        secondsSinceInput: TimeInterval, screenLocked: Bool
    ) -> Bool {
        guard let sessionTTY, frontmostIsITerm,
              userIsPresent(secondsSinceInput: secondsSinceInput, screenLocked: screenLocked)
        else { return false }
        return visibleTTYs.contains("/dev/\(sessionTTY)")
    }

    /// The Ghostty form: by tty when Ghostty reports ttys (1.4+), otherwise
    /// by working directory. Same presence rules as the iTerm2 form.
    nonisolated static func shouldSkipBanner(
        sessionTTY: String?, sessionDirectory: String?, frontmostIsGhostty: Bool,
        visible: [GhosttyTerminal], secondsSinceInput: TimeInterval, screenLocked: Bool
    ) -> Bool {
        guard frontmostIsGhostty,
              userIsPresent(secondsSinceInput: secondsSinceInput, screenLocked: screenLocked)
        else { return false }
        return ghosttyTarget(sessionTTY: sessionTTY,
                             projectPath: sessionDirectory.map { URL(fileURLWithPath: $0) },
                             in: visible) != nil
    }

    /// Input within the last minute and the screen unlocked. A terminal
    /// left in front while the user walked away must not swallow a banner.
    nonisolated static func userIsPresent(secondsSinceInput: TimeInterval, screenLocked: Bool) -> Bool {
        !screenLocked && secondsSinceInput <= 60
    }

    /// Live inputs for shouldSkipBanner. Local sessions only: a remote
    /// session's terminal cannot be matched to a tab on this Mac.
    nonisolated static func isSessionOnScreen(sessionID: UUID, tool: AgentTool, projectPath: URL?) -> Bool {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let anyInput = CGEventType(rawValue: UInt32.max)!
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        switch frontmost {
        case "com.googlecode.iterm2":
            guard let tty = tty(forSession: sessionID, tool: tool, projectPath: projectPath) else { return false }
            return shouldSkipBanner(sessionTTY: tty, frontmostIsITerm: true,
                visibleTTYs: visibleTTYs(), secondsSinceInput: idle, screenLocked: locked)
        case ghosttyBundleID:
            return shouldSkipBanner(
                sessionTTY: tty(forSession: sessionID, tool: tool, projectPath: projectPath),
                sessionDirectory: projectPath?.path, frontmostIsGhostty: true,
                visible: ghosttyVisibleTerminals(), secondsSinceInput: idle, screenLocked: locked)
        default:
            return false
        }
    }

    /// The ttys of every pane in the current tab of the frontmost window.
    private nonisolated static func visibleTTYs() -> [String] {
        guard isRunning("iTerm2") else { return [] }
        let script = """
        tell application "iTerm2"
          if (count of windows) is 0 then return ""
          set out to ""
          repeat with s in sessions of current tab of current window
            set out to out & (tty of s) & linefeed
          end repeat
          return out
        end tell
        """
        return (run("/usr/bin/osascript", ["-e", script]) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Session -> tty

    /// Where each tool's session-to-terminal facts come from. Live by
    /// default; a test hands in its own so the scoping rules below can be
    /// proved without a process or a terminal.
    struct SessionLookups: Sendable {
        var claudePid: @Sendable (UUID) -> Int?
        var grokPid: @Sendable (UUID) -> Int?
        var codexPid: @Sendable (UUID) -> Int?
        var antigravityPid: @Sendable (UUID) -> Int?
        /// Every live process of the tool (Kimi Code, BearCode or OpenCode)
        /// whose cwd is the directory.
        var directoryPids: @Sendable (AgentTool, String) -> [Int]
        /// The controlling terminal's name ("ttys004"), or nil for none.
        var tty: @Sendable (Int) -> String?
        /// The Kimi-family session's own process, proved by its hook
        /// (SessionProcessRegistry), while it is still that process.
        var boundPid: @Sendable (UUID) -> Int? = { _ in nil }

        nonisolated static let live = SessionLookups(
            claudePid: { TerminalFocuser.claudePid(forSession: $0) },
            grokPid: { TerminalFocuser.grokPid(forSession: $0) },
            codexPid: { TerminalFocuser.codexPid(forSession: $0) },
            antigravityPid: { TerminalFocuser.antigravityPid(forSession: $0) },
            directoryPids: { TerminalFocuser.directoryPids(tool: $0, cwd: $1) },
            tty: { TerminalFocuser.ttyName(pid: $0) },
            boundPid: { SessionProcessRegistry.livePid($0) }
        )
    }

    /// The terminal of the row's OWN process, found only by that tool's own
    /// lookup, or nil.
    ///
    /// This used to try every tool's lookup in turn for every row and end
    /// in a working-directory match for Kimi-family processes. A row whose
    /// own lookup missed (its process had exited, or OpenCode, which then
    /// had no lookup of its own) fell through to whatever Kimi process shared the
    /// directory, and Approve, Deny and Reply typed into that session.
    /// Every caller treats nil as "focus, never type", so a miss now stays
    /// a miss.
    ///
    /// Kimi, BearCode and OpenCode have no session-to-pid registry, and their
    /// processes are told apart only by working directory, which several
    /// sessions can share. So the directory resolves to a terminal only
    /// when every one of that tool's processes in it sits on the SAME tty
    /// (one session, or a launcher and its child). Two terminals means two
    /// sessions nothing here can tell apart, and the answer goes to neither.
    ///
    /// Even one terminal says only that ONE session is there, not that it
    /// is this row's: a session that died at its prompt left its row
    /// pinned, and the directory then resolved to whichever session
    /// remained, so Approve typed into that one's prompt. A Kimi-family
    /// session whose hook proved its process uses that process, and a
    /// keystroke answer (`forAnswer`) uses nothing else. Looking at a
    /// terminal, or pasting a reply the person typed for it, still falls
    /// back to the directory.
    nonisolated static func tty(
        forSession id: UUID, tool: AgentTool, projectPath: URL?, forAnswer: Bool = false,
        lookups: SessionLookups = .live
    ) -> String? {
        let pids = pids(
            forSession: id, tool: tool, projectPath: projectPath, forAnswer: forAnswer, lookups: lookups)
        return onlyTTY(of: pids, lookups: lookups)
    }

    private nonisolated static func onlyTTY(of pids: [Int], lookups: SessionLookups) -> String? {
        let ttys = Set(pids.compactMap(lookups.tty))
        return ttys.count == 1 ? ttys.first : nil
    }

    /// The processes that may be the row's own: the one its tool's lookup
    /// names or, where there is no such lookup, all of the tool's processes
    /// in the session's directory.
    private nonisolated static func pids(
        forSession id: UUID, tool: AgentTool, projectPath: URL?, forAnswer: Bool, lookups: SessionLookups
    ) -> [Int] {
        switch tool {
        case .claudeCode:  return lookups.claudePid(id).map { [$0] } ?? []
        case .grokBuild:   return lookups.grokPid(id).map { [$0] } ?? []
        case .codex:       return lookups.codexPid(id).map { [$0] } ?? []
        case .antigravity: return lookups.antigravityPid(id).map { [$0] } ?? []
        case .kimiCode, .bearCode, .openCode:
            if tool != .openCode {
                if let pid = lookups.boundPid(id) { return [pid] }
                if forAnswer { return [] }
            }
            // No session-to-process registry, so the directory, under the
            // one-terminal rule above.
            return projectPath.map { lookups.directoryPids(tool, $0.path) } ?? []
        }
    }

    /// Where what is typed for a session goes.
    struct TypingTarget: Equatable, Sendable {
        /// The session's own agent or, for one found by its directory,
        /// something that agent started.
        let pid: Int
        let tty: String
    }

    /// The terminal to type into for a session, or nil.
    ///
    /// `tty(forSession:)` says which terminal the session's process has,
    /// which is all that showing it takes. What is typed goes to whatever
    /// reads that terminal, so an answer and a reply need to know that this
    /// is the session's own agent and no other (`TerminalInput`). A Codex
    /// suspended with its request waiting kept its row and its terminal, and
    /// Approve on that row answered whichever agent had been started in its
    /// place.
    nonisolated static func typingTarget(
        forSession id: UUID, tool: AgentTool, projectPath: URL?, forAnswer: Bool,
        lookups: SessionLookups = .live, kernel: TerminalInput.Kernel = .live
    ) -> TypingTarget? {
        let pids = pids(
            forSession: id, tool: tool, projectPath: projectPath, forAnswer: forAnswer, lookups: lookups)
        guard let tty = onlyTTY(of: pids, lookups: lookups) else { return nil }
        return pids.map { TypingTarget(pid: $0, tty: tty) }.first { takesKeys($0, of: tool, kernel: kernel) }
    }

    /// Whether what is typed there goes to that agent now, and to no other.
    /// Asked again right before every script that types.
    nonisolated static func takesKeys(
        _ target: TypingTarget, of tool: AgentTool, kernel: TerminalInput.Kernel = .live
    ) -> Bool {
        TerminalInput.goes(to: target.pid, of: tool, at: "/dev/\(target.tty)", kernel: kernel)
    }

    private nonisolated static func ttyName(pid: Int) -> String? {
        let name = run("/bin/ps", ["-o", "tty=", "-p", "\(pid)"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty, name != "??" else { return nil }
        return name
    }

    /// Antigravity publishes the cleanest session-to-pid map of any tool
    /// here: it holds presence/<conversation-id>.lock open for the life of
    /// the session, so the kernel already knows which pid is which
    /// conversation. No directory matching, and two sessions in one repo
    /// stay distinguishable.
    private nonisolated static func antigravityPid(forSession id: UUID) -> Int? {
        AntigravityReader.liveConversations()
            .first { StableID.uuid(for: $0.key) == id }?
            .value
    }

    /// Kimi, its BearCode fork and OpenCode have no session-to-pid
    /// registry, but their processes keep the session's directory as cwd.
    /// Each tool's own names only: a BearCode row never resolves to a Kimi
    /// process in the same directory, nor an OpenCode row to either.
    nonisolated static func directoryPids(tool: AgentTool, cwd: String) -> [Int] {
        switch tool {
        case .openCode:
            return ProcessLiveness.pids(processNames: [OpenCodeMonitor.processName], cwd: cwd)
        case .kimiCode:
            return ProcessLiveness.pids(processNames: KimiMonitor.processNames, cwd: cwd)
        case .bearCode:
            // BearCode from 0.34.0 renames itself via process.title, so the
            // command-line match alone stopped finding it; older builds run
            // as node and only the command line does. Both are asked.
            return ProcessLiveness.pids(processNames: [KimiMonitor.BearCode.processName], cwd: cwd)
                + ProcessLiveness.pids(commandPattern: KimiMonitor.BearCode.commandPattern, cwd: cwd)
        default:
            return []
        }
    }

    /// The pid active_sessions.json names for the session, only while that
    /// pid is still the Grok process that opened it (ProcessIdentity). An
    /// entry outlives a crashed process, and its pid can go to anything.
    private nonisolated static func grokPid(forSession id: UUID) -> Int? {
        let active = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".grok/active_sessions.json")
        guard let data = BoundedRead.data(of: active),
              let entries = BoundedRead.json(data) as? [[String: Any]]
        else { return nil }
        for entry in entries {
            guard let sessionId = entry["session_id"] as? String,
                  sessionId.lowercased() == id.uuidString.lowercased(),
                  let pid = entry["pid"] as? Int,
                  ProcessIdentity.isProcess(
                    pid, names: ProcessIdentity.grokNames,
                    recordedAt: GrokBuildMonitor.openedAt(entry))
            else { continue }
            return pid
        }
        return nil
    }

    /// Codex has no session-to-pid registry, but the process that runs a
    /// session keeps its rollout file (whose name ends in the session id)
    /// open for appending, so lsof on that file names it. In a default launch
    /// of 0.157 and later that is Codex's background server, which has no
    /// terminal, and nothing says which program on a terminal shows the
    /// session: such a one is answered through the server (`CodexServer`).
    nonisolated static func codexPid(forSession id: UUID) -> Int? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        let suffix = "\(id.uuidString.lowercased()).jsonl"
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        var outputs: [String] = []
        for case let file as URL in enumerator
        where file.lastPathComponent.lowercased().hasSuffix(suffix) {
            outputs.append(run("/usr/sbin/lsof", ["-n", "-P", "-F", "p", file.path]) ?? "")
        }
        return codexHolder(
            inLsofOutputs: outputs, ownPid: Int(getpid()),
            isCodex: { ProcessIdentity.isNamedProcess($0, names: codexNames) },
            isAlive: { pid in pid_t(processID: pid).map { kill($0, 0) == 0 } ?? false })
    }

    nonisolated static let codexNames: Set<String> = ["codex"]

    /// The pure half of `codexPid`: `outputs` holds `lsof -F p` over each
    /// rollout file that names the session.
    ///
    /// This used to return the first live pid lsof printed, whatever
    /// process it was. The rollout sits in the user's own home, so any
    /// process of the user could hold it open, and one with a lower pid
    /// than Codex's took the row: Approve's `y`, Deny's ESC and a reply all
    /// went to that process's terminal, perhaps another agent's prompt.
    ///
    /// Now the row has a terminal only when exactly one live process holds
    /// the rollout, not counting SwarmBar's own reads of it, and that
    /// process is Codex run by this user (ProcessIdentity.isNamed). Two
    /// holders, a holder that is not Codex, or two rollouts claiming the
    /// session resolve to nothing, and every caller then focuses rather
    /// than types. No start time is asked for, as it is for a pid read from
    /// a record: lsof shows who holds the file now, so a pid outliving its
    /// process does not arise, and a resumed session's Codex starts after
    /// its rollout was created.
    nonisolated static func codexHolder(
        inLsofOutputs outputs: [String], ownPid: Int, isCodex: (Int) -> Bool, isAlive: (Int) -> Bool
    ) -> Int? {
        guard outputs.count == 1, let output = outputs.first else { return nil }
        let holders = Set(output.split(separator: "\n")
            .filter { $0.hasPrefix("p") }
            .compactMap { Int($0.dropFirst()) })
            .filter { $0 != ownPid && isAlive($0) }
        guard holders.count == 1, let pid = holders.first, isCodex(pid) else { return nil }
        return pid
    }

    /// The session's live Claude Code pid, from the same records and the
    /// same identity test as discovery.
    nonisolated static func claudePid(forSession id: UUID) -> Int? {
        claudePidsBySession()[id.uuidString.lowercased()]
    }

    /// sessionId to pid for every live Claude session record, read once.
    /// Discovery calls this instead of `claudePid(forSession:)` per
    /// session: same walk and re-parse cost, paid once per poll instead of
    /// once per session per poll.
    ///
    /// `home` and `isLive` come from discovery's context, so the same walk
    /// can read a remote host's mirrored records against its process table.
    /// `isLive` gets the pid and when the record says its session started,
    /// and locally holds the pid to being that Claude process
    /// (ProcessIdentity): a record outlives its process, and the pid in it
    /// can belong to anything by the time it is read.
    ///
    /// `isOver` says that the pass this belongs to has no time left, and
    /// what was found by then is all there is.
    nonisolated static func claudePidsBySession(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        isLive: (Int, Date?) -> Bool = {
            ProcessIdentity.isProcess($0, names: ProcessIdentity.claudeNames, recordedAt: $1)
        },
        isOver: () -> Bool = { false }
    ) -> [String: Int] {
        let fm = FileManager.default
        var result: [String: Int] = [:]
        let entries = (try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(".claude") {
            let sessionsDir = entry.appendingPathComponent("sessions")
            let records = (try? fm.contentsOfDirectory(
                at: sessionsDir, includingPropertiesForKeys: [.creationDateKey])) ?? []
            for record in records where record.pathExtension == "json" {
                guard !isOver() else { return result }
                guard let data = BoundedRead.data(of: record, limit: maxClaudeRecordBytes),
                      let json = autoreleasepool(invoking: { BoundedRead.json(data) }) as? [String: Any],
                      let sessionId = BoundedRead.name(json["sessionId"])?.lowercased(),
                      let pid = json["pid"] as? Int,
                      isLive(pid, claudeRecordTime(json, file: record))
                else { continue }
                result[sessionId] = pid
            }
        }
        return result
    }

    /// Claude Code's record of a running session is a few hundred bytes. A
    /// home holds as many as its owner likes, and each is parsed whole.
    nonisolated static let maxClaudeRecordBytes = 64 * 1024

    /// When a Claude session record was written by its process: its own
    /// startedAt (milliseconds since 1970), or the file's creation time for
    /// a record without one. Either is after the process started.
    nonisolated static func claudeRecordTime(_ json: [String: Any], file: URL) -> Date? {
        if let millis = json["startedAt"] as? Double, millis > 0 {
            return Date(timeIntervalSince1970: millis / 1000)
        }
        return (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// pid for every codex rollout file currently held open, in one sweep.
    /// The per session version (`codexPid(forSession:)`) walks the whole
    /// sessions tree and spawns lsof each time; discovery called it once
    /// per session per poll.
    ///
    /// This does not filter lsof by process name (`-c codex`): there was
    /// no live Codex process available to confirm that filter matches the
    /// real process name, so this takes the slower but verifiably correct
    /// path the plan describes as the fallback: an unfiltered system-wide
    /// lsof, with results narrowed by the `~/.codex/sessions` path prefix
    /// instead of by process name.
    ///
    /// `-n` and `-P` are load bearing for speed, not for output. Without
    /// them lsof reverse-resolves every network socket on the machine, and
    /// this call is on a five second poll: measured on a real machine it
    /// took 25.3 seconds and returned 46,181 lines, so the Codex monitor's
    /// true cadence was about thirty seconds and a full descriptor scan ran
    /// forever. With them it takes 0.16 seconds. The flags only affect how
    /// NETWORK addresses are printed, never file paths, which is all this
    /// reads: against a fixed set of pids both spellings produce identical
    /// output.
    ///
    /// Nil when lsof did not run to its end, or printed nothing (it lists
    /// itself at least). That used to read as no rollout being open, which
    /// is now evidence that an old one has nothing waiting
    /// (CodexMonitor.isHeldOpen), so "could not look" has to stay apart.
    ///
    /// lsof prints the path the kernel resolved. With ~/.codex a link, the
    /// unresolved root matched nothing it printed, and every rollout there
    /// read as open in no process, so the root is resolved first.
    nonisolated static func codexPidsBySessionSuffix(
        sessionsRoot: String = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions").path,
        sweep: () -> String? = { openFiles() }
    ) -> [String: Int]? {
        guard let output = sweep(), !output.isEmpty else { return nil }
        return codexPids(
            inLsofOutput: output, sessionsRoot: CodexMonitor.realPath(sessionsRoot) ?? sessionsRoot)
    }

    /// Every file this user's processes have open, or nil when lsof failed.
    ///
    /// lsof is always told a locale. Without one it writes each byte outside
    /// ASCII as an escape, and an app started from Finder has none to pass
    /// on, so with an accent anywhere in the resolved path nothing it
    /// printed matched.
    nonisolated static func openFiles(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        run("/usr/sbin/lsof", ["-n", "-P", "-F", "pn"], mustSucceed: true,
            environment: environment.merging(["LC_ALL": "en_US.UTF-8"]) { _, ours in ours })
    }

    /// The parsing half, split out from the shell-out so it can be tested.
    ///
    /// It is worth testing precisely because it fails silently: the keys
    /// here are looked up as "\(uuid.lowercased()).jsonl", so a suffix
    /// length or case that does not match means every lookup misses and
    /// every Codex session reads as dead, with nothing logged and no
    /// visible error. That is a whole tool quietly showing wrong liveness.
    ///
    /// `-F pn` prints a p<pid> line then the n<path> lines belonging to it,
    /// so the current p line owns the paths that follow. Split as bytes: a
    /// name may end in a carriage return, which text takes together with the
    /// newline after it for one character that is not a newline.
    nonisolated static func codexPids(
        inLsofOutput output: String, sessionsRoot: String
    ) -> [String: Int] {
        /// <36-char-uuid>.jsonl
        let suffixLength = 42
        var result: [String: Int] = [:]
        var currentPid: Int?
        for bytes in output.utf8.split(separator: UInt8(ascii: "\n")) {
            let line = Substring(bytes)
            if line.hasPrefix("p") {
                currentPid = Int(line.dropFirst())
            } else if line.hasPrefix("n"), let pid = currentPid {
                let path = String(line.dropFirst())
                guard path.hasPrefix(sessionsRoot),
                      path.hasSuffix(".jsonl"),
                      let name = path.split(separator: "/").last,
                      name.hasPrefix("rollout-"), name.count >= suffixLength
                else { continue }
                result[String(name.suffix(suffixLength)).lowercased()] = pid
            }
        }
        return result
    }

    // MARK: - tty -> terminal tab

    private nonisolated static func focusRunningTerminal(device: String) -> Bool {
        if isRunning("iTerm2"), runScript(iTermScript(device: device)) == "FOCUSED" {
            bringForward(bundleID: "com.googlecode.iterm2")
            return true
        }
        if isRunning("Terminal"), runScript(terminalScript(device: device)) == "FOCUSED" {
            bringForward(bundleID: "com.apple.Terminal")
            return true
        }
        return false
    }

    private nonisolated static func iTermScript(device: String) -> String {
        """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if tty of s is "\(device)" then
                  select s
                  select t
                  select w
                  activate
                  return "FOCUSED"
                end if
              end repeat
            end repeat
          end repeat
          return "MISS"
        end tell
        """
    }

    private nonisolated static func terminalScript(device: String) -> String {
        """
        tell application "Terminal"
          repeat with w in windows
            repeat with t in tabs of w
              if tty of t is "\(device)" then
                set selected of t to true
                set index of w to 1
                activate
                return "FOCUSED"
              end if
            end repeat
          end repeat
          return "MISS"
        end tell
        """
    }

    // MARK: - Helpers

    private nonisolated static func isRunning(_ processName: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-xq", processName]
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// What `runScript` hands osascript: its arguments, and its standard input.
    struct ScriptInvocation: Equatable {
        let arguments: [String]
        let input: String
    }

    /// The script and its data both go in on standard input, and osascript
    /// is given only "-" to say so.
    ///
    /// They used to be osascript's arguments: the script with `-e`, the
    /// data after it. Any account on the Mac can list another's process
    /// arguments while it runs, and these held the reply being pasted (in
    /// the paste script's source) and the text read off the terminal (the
    /// prompt panel, with the command under approval, as data). A pipe is
    /// held by the two processes alone.
    ///
    /// The data still never becomes source. Each value is written as the
    /// list of its scalars' numbers, so nothing in it can end a literal or
    /// be read as a word: the only tokens are digits and commas SwarmBar
    /// wrote. Those of one value are one string, which `character id` takes
    /// apart again. Written as a list of numbers they broke the script: it
    /// has room for some 32,000 literals in all and a list for 10,000, which
    /// a prompt on a tall and wide terminal is past. The script itself,
    /// unchanged, is wrapped in a script object whose run handler gets the
    /// values as its `argv`, exactly as osascript's arguments arrived before.
    ///
    /// Except for a byte order mark at the start of one. `run script` takes
    /// that for a mark and drops it, and one the wrong way round turns every
    /// character after it around. A row of a prompt that opened with one was
    /// then found where there was none, so such a value is given another in
    /// front, to lose in its place.
    nonisolated static func scriptInvocation(_ script: String, arguments: [String]) -> ScriptInvocation {
        guard !arguments.isEmpty else { return ScriptInvocation(arguments: ["-"], input: script) }
        let values = arguments.map { value in
            let first = value.unicodeScalars.first?.value
            let mark = first == 0xFEFF || first == 0xFFFE ? "\u{FEFF}" : ""
            return "my swarmbarText(\"\((mark + value).unicodeScalars.map { String($0.value) }.joined(separator: ","))\")"
        }
        let wrapped = """
            script swarmbarScript
            \(script)
            end script
            on swarmbarText(spelled)
              if (count of spelled) is 0 then return ""
              set AppleScript's text item delimiters to ","
              set theIds to text items of spelled
              set AppleScript's text item delimiters to ""
              return character id theIds
            end swarmbarText
            return run script swarmbarScript with parameters {\(values.joined(separator: ", "))}
            """
        return ScriptInvocation(arguments: ["-"], input: wrapped)
    }

    /// `arguments` reach the script's `on run argv` handler as data, never
    /// as source, which is how anything read off a terminal gets in.
    nonisolated static func runScript(_ script: String, arguments: [String] = []) -> String? {
        osascript(script, arguments: arguments)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The same with all that osascript printed, to the last blank.
    private nonisolated static func osascript(_ script: String, arguments: [String]) -> String? {
        let invocation = scriptInvocation(script, arguments: arguments)
        return run("/usr/bin/osascript", invocation.arguments, input: invocation.input)
    }

    /// iTerm2, as far as anything here reads it or types into it. A test
    /// brings its own, and sees which scripts reach a terminal, and when,
    /// without one.
    struct ITerm: Sendable {
        var isRunning: @Sendable () -> Bool
        /// Runs a script, which gets `arguments` as its argv, and returns
        /// what it printed, or nil when osascript could not start.
        var run: @Sendable (_ script: String, _ arguments: [String]) -> String?

        nonisolated static let live = ITerm(
            isRunning: { TerminalFocuser.isRunning("iTerm2") },
            run: { TerminalFocuser.osascript($0, arguments: $1) })
    }

    /// `mustSucceed` gives nil for a tool that failed or was killed, whose
    /// output may be cut short, as for one that never started.
    private nonisolated static func run(
        _ tool: String, _ arguments: [String], input: String? = nil, mustSucceed: Bool = false,
        environment: [String: String]? = nil
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        let stdin = input.map { _ in Pipe() }
        if let stdin { process.standardInput = stdin }
        do { try process.run() } catch { return nil }
        if let stdin, let input {
            // osascript reads all of its input before it runs anything, so
            // writing it whole here cannot wait on the output below. A child
            // that died first fails the write (SIGPIPE is ignored app-wide).
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if mustSucceed, process.terminationReason != .exit || process.terminationStatus != 0 { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
