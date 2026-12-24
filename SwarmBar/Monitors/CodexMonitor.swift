import Foundation
import Synchronization

/// Codex CLI: sessions live at ~/.codex/sessions/YYYY/MM/DD/
/// rollout-<timestamp>-<uuid>.jsonl. The first line (session_meta) carries
/// cwd and session id; event_msg / response_item lines carry activity.
struct CodexMonitor: SessionMonitor {
    nonisolated static let discoveryWindow: TimeInterval = 8 * 60 * 60

    /// Read once, computed once per file version; see CachedMeta below for
    /// why this one is safe to cache in full.
    private struct CachedMeta: Sendable {
        let cwd: String?
        let sessionId: String?
        /// Rides the same cache as cwd and sessionId, since all three come
        /// from the one session_meta line at the head of the file.
        let isSubagent: Bool
    }

    /// A rollout as the walk of a pass found it. Size and date are the
    /// version the caches keep it by.
    private struct Rollout {
        let file: URL
        let size: Int
        let modified: Date
        let created: Date?
    }

    /// Caches only the raw tail text, never the parsed SessionStatus:
    /// CodexSessionParser.parse takes `now` and downgrades to idle once a
    /// line goes stale (staleAfter), so a cached parse would freeze that
    /// time-dependent verdict (`readings` keeps the ones that have none).
    /// Internal rather than private so a test can show eviction reaches
    /// the scanned root under its real path. A nil kept here says the file
    /// was read and holds no complete record in reach, so that finding out
    /// is not paid for again at every poll.
    nonisolated static let tailCache = TailCache<String?>()

    /// The head only carries session_meta (cwd, session id, and whether the
    /// rollout belongs to a subagent), a pure function of the file's bytes
    /// with no time dependency, so the parsed meta itself is safe to cache
    /// in full, unlike the tail's status.
    private nonisolated static let headCache = TailCache<CachedMeta>()

    func start(into store: SessionStore) async {
        while !Task.isCancelled {
            if !store.isPaused {
                let now = Date.now
                let sessions = await Task.detached {
                    var context = DiscoveryContext.local()
                    let codexHome = context.home.appendingPathComponent(".codex")
                    context.codexSessionsWaiting = { CodexServer.waiting(among: $0, codexHome: codexHome) }
                    return Self.discover(now: now, context: context)
                }.value
                store.sync(tool: .codex, sessions: sessions)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// The session's status from its tail, reading further back when the
    /// usual window holds nothing the parser reads. Codex 0.157 writes bulk
    /// records the parser ignores (token_count, item_completed, reasoning,
    /// token_usage_record), and when the last 64KB were only those the
    /// session parsed to nothing and was dropped, deleting its row and its
    /// alert history. Replayed against a real 48MB rollout, that was about
    /// one poll in ten. Those records never change status, so the newest
    /// readable line further back is still the session's current state.
    ///
    /// A waiting escalation is read further back too, when the tail does
    /// not reach the current turn's start. Approve is offered only when
    /// exactly one escalation waits in the turn, and an earlier one whose
    /// record ended before the tail began was invisible, so a harmless
    /// later call passed for the only one while `y` approved the earlier.
    /// The parser names no request until the text holds the turn's start
    /// or the file's, and this gives it the most it will get: past the
    /// ceiling the row says it cannot tell and offers the terminal.
    ///
    /// `fromStart` says `tail` runs from the file's real start. The
    /// discovery cache keeps only the text, so callers that do not know
    /// pass false, and the wider read below finds out.
    ///
    /// A request named from any of these reads is exact only for its turn,
    /// and a code-mode cell that yielded before the text read began may
    /// still be running and asking. So it is offered for approval only when
    /// CodexCellLedger, which reads the whole file, finds no cell running;
    /// otherwise the row says it cannot tell.
    ///
    /// `isServed` says that Codex's own server runs the session. An answer to
    /// it goes to one request, by its number, once the server has said that
    /// it waits and what it is, so nothing hangs on what else may be asking
    /// or on what the rollout says is a prompt. A host's long rollout has a
    /// hole in it here for as long as it is watched, which may hide a cell,
    /// and its session never got Approve for that.
    ///
    /// `budget` is what the pass this read belongs to may still read. Nil
    /// when nothing in reach says anything of the session, or the budget ran
    /// out before that was known.
    nonisolated static func parsedStatus(
        of file: URL, tail: String, fromStart: Bool = false, now: Date,
        budget: CodexCellLedger.Budget = CodexCellLedger.Budget(), isServed: Bool = false
    ) -> ParsedStatus? {
        guard let read = try? textStatus(
            of: file, tail: tail, fromStart: fromStart, now: now, budget: budget, asks: isServed).status
        else { return nil }
        return isServed ? read : weighingCells(read, of: file, budget: budget)
    }

    /// True as well where the part of a rollout that would tell was never
    /// shipped here.
    nonisolated static let earlierCellReason =
        "SwarmBar cannot rule out that a Codex script started earlier in this session is asking too, so it cannot tell which request is on screen. Review it in the terminal."

    /// `parsed`, its request no longer exact when a cell of the rollout may
    /// be running.
    private nonisolated static func weighingCells(
        _ parsed: ParsedStatus, of file: URL, budget: CodexCellLedger.Budget
    ) -> ParsedStatus {
        guard case .waitingApproval(let prompt) = parsed.status, prompt.offersApprove,
              CodexCellLedger.mayHaveRunningCell(file, budget: budget)
        else { return parsed }
        return ParsedStatus(
            status: .waitingApproval(command: .unreadable(earlierCellReason)),
            cwd: parsed.cwd, attentionEventID: parsed.attentionEventID)
    }

    /// The pass's budget ran out before the rollout was read far enough,
    /// which says nothing of it.
    private struct NotRead: Error {}

    /// `parsedStatus` from the rollout's text alone, and whether all it
    /// takes was read. A wider read that was needed and not made leaves what
    /// the tail says of a waiting request, which is that it cannot tell.
    private nonisolated static func textStatus(
        of file: URL, tail: String, fromStart: Bool, now: Date, budget: CodexCellLedger.Budget, asks: Bool = false
    ) throws -> (status: ParsedStatus?, whole: Bool) {
        guard budget.hasTime else { throw NotRead() }
        if let parsed = CodexSessionParser.parseDetails(tail: tail, now: now, fromStart: fromStart, asks: asks) {
            var whole = true
            if case .waitingApproval = parsed.status,
               CodexSessionParser.needsEarlierText(tail: tail, fromStart: fromStart, asks: asks) {
                do {
                    if let wider = try text(of: file, startingAt: ClaudeCodeMonitor.maxTailBytes, budget: budget),
                       let widerParsed = CodexSessionParser.parseDetails(
                           tail: wider.text, now: now, fromStart: wider.fromStart, asks: asks) {
                        return (try reviewed(
                            widerParsed, of: file, tail: wider.text, fromStart: wider.fromStart, now: now,
                            budget: budget, asks: asks), true)
                    }
                } catch {
                    whole = false
                }
            }
            return (try reviewed(
                parsed, of: file, tail: tail, fromStart: fromStart, now: now, budget: budget, asks: asks), whole)
        }
        for start in [1 << 20, ClaudeCodeMonitor.maxTailBytes] {
            guard let wider = try text(of: file, startingAt: start, budget: budget),
                  let parsed = CodexSessionParser.parseDetails(
                      tail: wider.text, now: now, fromStart: wider.fromStart, asks: asks)
            else { continue }
            return (try reviewed(
                parsed, of: file, tail: wider.text, fromStart: wider.fromStart, now: now, budget: budget,
                asks: asks), true)
        }
        return (nil, true)
    }

    /// The end of a rollout, from a window of `start` bytes up, or nil when
    /// it holds no complete record in reach. Every window over `free` bytes
    /// comes out of the pass's budget before it is read, and none is read
    /// once the pass is out of time. Foundation's copies of the windows go
    /// with each read, rather than piling up to the budget's size by the end
    /// of the pass.
    fileprivate nonisolated static func text(
        of file: URL, startingAt start: Int, budget: CodexCellLedger.Budget, free: Int = 0
    ) throws -> (text: String, fromStart: Bool)? {
        guard budget.hasTime else { throw NotRead() }
        return try autoreleasepool {
            try ClaudeCodeMonitor.tailText(of: file, startingAt: start) { bytes in
                try pay(bytes, from: budget, free: free)
            }.map { read in
                newestRecords(in: read.text).map { ($0, false) } ?? read
            }
        }
    }

    /// Less than any record of Codex's own takes: the time, the type and the
    /// braces of an empty one come to over seventy bytes.
    nonisolated static let minRecordBytes = 64

    /// The end of `text` when it holds more records than a real rollout has
    /// room for in as many bytes, or nil when it does not.
    ///
    /// What a window costs to go through is in its records as much as in its
    /// bytes, and whoever owns a home writes those. One rollout whose last
    /// 4 MB were lines of a byte each held every poll of its host for fifteen
    /// seconds, without ever changing. Cut here, such a window is simply a
    /// shorter one, and says as little of what came before it.
    private nonisolated static func newestRecords(in text: String) -> String? {
        let most = max(text.utf8.count, ClaudeCodeMonitor.tailBytes) / minRecordBytes
        let start = text.utf8.withContiguousStorageIfAvailable { bytes -> Int in
            let raw = UnsafeRawBufferPointer(bytes)
            func newline(from index: Int) -> Int? {
                CodexCellLedger.index(of: UInt8(ascii: "\n"), in: raw, from: index)
            }
            var records = 0, at = 0
            while let end = newline(from: at) { (records, at) = (records + 1, end + 1) }
            at = 0
            while records > most, let end = newline(from: at) { (records, at) = (records - 1, end + 1) }
            return at
        }
        guard let start, start > 0 else { return nil }
        return String(Substring(text.utf8.dropFirst(start)))
    }

    /// Pays for one window of a read, or throws when the pass has nothing
    /// left for it. Up to `free` bytes cost only time.
    private nonisolated static func pay(_ bytes: Int, from budget: CodexCellLedger.Budget, free: Int) throws {
        guard bytes <= free ? budget.hasTime : budget.take(bytes) else { throw NotRead() }
    }

    /// The usual tail as `tailCache` keeps it: nil for a file with no
    /// complete record in reach. One that was not read, for want of budget or
    /// because it could not be opened, throws and is kept by nobody. Kept as
    /// a nil it lost the session its row until the file changed, and a
    /// rollout does not change while its prompt waits.
    ///
    /// Its first window is free, since every rollout has one; the longer
    /// ones that a record bigger than that takes are not, or a home of files
    /// that are each one endless record would cost 8 MB apiece.
    fileprivate nonisolated static func tail(of file: URL, budget: CodexCellLedger.Budget) throws -> String? {
        let first = ClaudeCodeMonitor.tailBytes
        return try text(of: file, startingAt: first, budget: budget, free: first)?.text
    }

    /// What a pass made of one version of a rollout.
    private struct Reading: Sendable {
        let size: Int
        let modified: Date
        /// Nil when nothing in reach says anything of the session.
        let status: ParsedStatus?
        /// Whether that version will never read otherwise: all it takes was
        /// read, and the status is not one that goes idle with time.
        let holds: Bool
    }

    /// Each rollout as a pass last read it, by path, for one that does not
    /// get to read it again, or need not. A rollout does not change while its
    /// prompt waits, and what it takes to read the request, up to 4 MB, was
    /// read and parsed at every poll for as long as it did.
    private nonisolated static let readings = Mutex<[String: Reading]>([:])

    /// What a row says of `rollout`, or nil when it makes none.
    private nonisolated static func status(
        of rollout: Rollout, now: Date, budget: CodexCellLedger.Budget
    ) -> ParsedStatus? {
        let path = rollout.file.path
        let last = readings.withLock { $0[path] }
        if let last, last.holds, last.size == rollout.size, last.modified == rollout.modified { return last.status }
        do {
            let read = try autoreleasepool {
                try cachedTail(of: rollout, budget: budget).map {
                    try textStatus(of: rollout.file, tail: $0, fromStart: false, now: now, budget: budget)
                } ?? (status: nil, whole: true)
            }
            let ages = switch read.status?.status {
            case .working, .runningTool, .waitingInput, .idle: true
            case .waitingApproval, .done, nil: false
            }
            readings.withLock {
                $0[path] = Reading(
                    size: rollout.size, modified: rollout.modified, status: read.status, holds: read.whole && !ages)
            }
            return read.status
        } catch {
            return unread(rollout, last: last?.status, because: error, now: now)
        }
    }

    /// What a row says when its rollout was not read, for want of budget or
    /// because the file could not be: what it said when it was last read,
    /// aged as the parser ages it, but with no request to approve, since
    /// another may have taken its place.
    ///
    /// One never read claims nothing. Saying it waits on an approval would
    /// tell the person so for a session Codex's own reviewer answers. Nor is
    /// it left out, which would delete the row and what the store remembers
    /// of its alerts, and of an answer already sent. A later pass reads it.
    /// Only a file that cannot be read and never was has no row.
    private nonisolated static func unread(
        _ rollout: Rollout, last: ParsedStatus?, because error: any Error, now: Date
    ) -> ParsedStatus? {
        let stale = now.timeIntervalSince(rollout.modified) > CodexSessionParser.staleAfter
        guard let last else {
            guard error is NotRead else { return nil }
            return ParsedStatus(status: stale ? .idle : .working(activity: unreadActivity), cwd: nil)
        }
        switch last.status {
        case .waitingApproval(let prompt) where prompt.offersApprove:
            return ParsedStatus(
                status: .waitingApproval(command: .unreadable(notReadAgainReason)),
                cwd: nil, attentionEventID: last.attentionEventID)
        case .waitingApproval, .done, .idle:
            return last
        case .working, .runningTool, .waitingInput:
            return stale ? ParsedStatus(status: .idle, cwd: nil) : last
        }
    }

    nonisolated static let unreadActivity = "Still reading this session…"
    nonisolated static let notReadAgainReason =
        "SwarmBar has not read this session again yet, so it cannot tell whether this request is still on screen. Review it in the terminal."

    /// A Codex prompt re-read with the session's reviewer, which usually
    /// sits far behind the tail. Under auto_review nobody is asked, and
    /// showing each escalation as "needs your approval" sent a notification
    /// for every one Codex's reviewer approved by itself seconds later.
    private nonisolated static func reviewed(
        _ parsed: ParsedStatus, of file: URL, tail: String, fromStart: Bool, now: Date,
        budget: CodexCellLedger.Budget, asks: Bool
    ) throws -> ParsedStatus {
        guard case .waitingApproval = parsed.status,
              parsed.attentionEventID?.hasPrefix("call:") == true
        else { return parsed }
        // What the text says when nobody is asked. Still a prompt, it names
        // a reviewer of its own, newer than any further back.
        let unasked = CodexSessionParser.parseDetails(
            tail: tail, now: now, reviewer: "auto_review", fromStart: fromStart, asks: asks) ?? parsed
        if case .waitingApproval = unasked.status { return parsed }
        guard let reviewer = reviewer(of: file, budget: budget) else { throw NotRead() }
        return reviewer == "auto_review" ? unasked : parsed
    }

    /// `latestReviewer`, looked for once per file version.
    private nonisolated static func reviewer(of file: URL, budget: CodexCellLedger.Budget) -> String? {
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return reviewerCache.value(
            for: file, size: values?.fileSize ?? 0,
            modified: values?.contentModificationDate ?? .distantPast,
            compute: { latestReviewer(of: file, budget: budget) })
    }

    /// What a session asks that Codex's server says is waiting on an
    /// approval, where its rollout, read as `read`, does not say so by
    /// itself. A rule of the person's own, or the `untrusted` policy, asks
    /// about a call that looks like any other. Under Codex's own reviewer
    /// nobody is asked, whatever the server waits on.
    private nonisolated static func asked(
        in rollout: Rollout, read: ParsedStatus, now: Date, budget: CodexCellLedger.Budget
    ) -> ParsedStatus {
        guard let tail = try? cachedTail(of: rollout, budget: budget),
              let parsed = parsedStatus(of: rollout.file, tail: tail, now: now, budget: budget, isServed: true)
        else { return read }
        if case .waitingApproval = parsed.status { return parsed }
        guard let reviewer = reviewer(of: rollout.file, budget: budget), reviewer != "auto_review" else { return read }
        // The rollout stands still while Codex waits, so its size tells this
        // request from the next.
        return ParsedStatus(
            status: .waitingApproval(command: .unreadable(unnamedRequestReason)), cwd: read.cwd,
            attentionEventID: "asks:\(rollout.size)")
    }

    nonisolated static let unnamedRequestReason =
        "Codex is asking for an approval, and SwarmBar cannot tell what for. Answer it in the terminal."
    nonisolated static let subagentAsksReason =
        "A Codex subagent in this session is asking for an approval. Answer it in the terminal."

    /// The reviewer named by the newest turn_context, cached per file
    /// version. "" records that none was found within the scan.
    nonisolated static let reviewerCache = TailCache<String>()

    /// How far back the reviewer is looked for. Codex writes a turn_context
    /// once per turn and a turn can run long: on the machine where this was
    /// measured the longest was 33 MB, the median about 1 MB. Past this the
    /// reviewer is unknown and the call is treated as the person's, as it
    /// was before the reviewer was read at all.
    nonisolated static let maxReviewerScanBytes = 64 << 20

    /// The longest turn_context read, far past the few kilobytes one takes
    /// with a project's instructions in it.
    private nonisolated static let maxTurnContextBytes = ClaudeCodeMonitor.maxTailBytes

    /// The reviewer named by the newest turn_context in the file: "" when it
    /// was looked for and is not known, nil when the pass's budget ran out
    /// first or the file could not be read, which says nothing either way.
    ///
    /// Read backwards from the end a chunk at a time, forwards within each
    /// chunk, and all that is kept between chunks is where the line reaching
    /// back out of the last one ends and whether the marker is in it. So
    /// each byte is read once, and a line that both spans chunks and holds
    /// the marker once more. The scan used to join each chunk to everything
    /// read since the last newline and split it all again, so a file with no
    /// newline cost the square of its length: a sparse one, which costs its
    /// maker nothing, took five seconds and two gigabytes, and one home full
    /// of them held the poll for every user of its host.
    ///
    /// A NUL ends it. No rollout holds one, so it is a hole in a remote
    /// mirror, and what the hole hides may be a newer turn_context than any
    /// before it. Nor does it go back past what CodexCellLedger has read,
    /// which noted the reviewer on its way through: once the ledger has
    /// caught up, only what the file grew by is looked at.
    ///
    /// `chunkBytes` is for tests, which meet every boundary with small ones.
    nonisolated static func latestReviewer(
        of file: URL, budget: CodexCellLedger.Budget = CodexCellLedger.Budget(), chunkBytes: Int = 1 << 20
    ) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return "" }
        let size = Int(info.st_size)
        let known = CodexCellLedger.reviewerSoFar(in: file, fd: fd, info: info)
        // The ledger stops where a line starts; the scan's reach may not.
        let floor = max(size - maxReviewerScanBytes, known?.unreadFrom ?? 0, 0)
        let floorStartsALine = floor == (known?.unreadFrom ?? 0)

        var open = OpenLine(end: size)
        var end = size
        while end > floor {
            let start = max(end - chunkBytes, floor)
            // A marker cut by the end of this chunk is found with the first
            // bytes of the one after it.
            let count = end - start
            let held = min(count + CodexCellLedger.turnContextMarker.count - 1, size - start)
            guard budget.take(held) else { return nil }
            guard let chunk = CodexCellLedger.bytes(fd, at: UInt64(start), count: held) else { return nil }
            let (lines, hole) = chunk.withUnsafeBytes {
                markedLines(in: $0, count: count, at: start, startsALine: start == floor && floorStartsALine, open: &open)
            }
            for line in lines.reversed() {
                // Too long to be one, or to say what it is.
                guard line.count <= maxTurnContextBytes else { return "" }
                let text: [UInt8]
                if line.upperBound <= start + held {
                    text = Array(chunk[line.lowerBound - start..<line.upperBound - start])
                } else {
                    guard budget.take(line.count) else { return nil }
                    guard let whole = CodexCellLedger.bytes(fd, at: UInt64(line.lowerBound), count: line.count)
                    else { return nil }
                    text = whole
                }
                if let reviewer = CodexCellLedger.reviewer(in: text) { return reviewer }
            }
            if hole { return "" }
            end = start
        }
        return floorStartsALine ? known?.reviewer ?? "" : ""
    }

    /// The line `latestReviewer` has seen the end of and not the start.
    private struct OpenLine {
        /// Where it ends in the file.
        var end: Int
        /// Whether the marker is in the part of it seen.
        var marked = false
    }

    /// The lines holding the marker that start in one chunk, by where they
    /// stand in the file, oldest first, and whether a hole ends the look
    /// there. `raw` is the chunk at `start`, `count` bytes of it and the few
    /// after them that a marker could run into. `open` comes in as the line
    /// that reaches back into this chunk and goes out as the one that
    /// reaches back out of it.
    private nonisolated static func markedLines(
        in raw: UnsafeRawBufferPointer, count: Int, at start: Int, startsALine: Bool, open: inout OpenLine
    ) -> (lines: [Range<Int>], hole: Bool) {
        func isMarked(_ range: Range<Int>) -> Bool {
            CodexCellLedger.contains(CodexCellLedger.turnContextMarker, in: UnsafeRawBufferPointer(rebasing: raw[range]))
        }
        func newline(from index: Int) -> Int? {
            CodexCellLedger.index(of: UInt8(ascii: "\n"), in: raw, from: index).flatMap { $0 < count ? $0 : nil }
        }
        // Only what follows the last NUL counts, and it starts mid-line.
        var low = 0
        if let nul = CodexCellLedger.index(of: 0, in: raw, from: 0), nul < count {
            low = count
            while raw[low - 1] != 0 { low -= 1 }
        }
        let hole = low > 0
        var at = low
        if hole || !startsALine {
            guard let first = newline(from: low) else {
                open.marked = open.marked || isMarked(low..<raw.count)
                return ([], hole)
            }
            at = first + 1
        }
        let reachesBack = OpenLine(end: start + at - 1, marked: at > 0 && isMarked(low..<at))
        var lines: [Range<Int>] = []
        while let next = newline(from: at) {
            if isMarked(at..<next) { lines.append(start + at..<start + next) }
            at = next + 1
        }
        if open.marked || isMarked(at..<raw.count) { lines.append(start + at..<open.end) }
        open = reachesBack
        return (lines, hole)
    }

    private nonisolated static let standsStill: TimeInterval = 2

    /// A row of a pass before it is weighed against the others.
    private struct Found {
        let rollout: Rollout
        let meta: CachedMeta?
        let parsed: ParsedStatus
        let id: UUID
        /// The process that has its rollout open.
        let pid: Int?
        /// Whether that is Codex's own server (see `parsedStatus`).
        let isServed: Bool
    }

    nonisolated static func discover(
        now: Date, context: DiscoveryContext = .local(),
        budget: CodexCellLedger.Budget = CodexCellLedger.Budget()
    ) -> [AgentSession] {
        let fm = FileManager.default
        let root = context.home.appendingPathComponent(".codex/sessions")
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        ) else { return [] }

        let holders = context.processes.codexPidsBySessionSuffix(sessionsRoot: root.path)
        var recent: [Rollout] = []
        // Too old for a row, or undated, and weighed as threads all the same
        // since a process has them open (isHeldOpen).
        var older: [Rollout] = []
        // An old rollout is there that no process was seen to have open.
        var olderNotSeenOpen = false
        for case let file as URL in enumerator {
            guard file.pathExtension == "jsonl",
                  file.lastPathComponent.hasPrefix("rollout-")
            else { continue }
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey])
            let rollout = Rollout(
                file: file, size: values?.fileSize ?? 0,
                modified: values?.contentModificationDate ?? .distantPast, created: values?.creationDate)
            if now.timeIntervalSince(rollout.modified) < discoveryWindow {
                recent.append(rollout)
            } else if isHeldOpen(file, by: holders) {
                older.append(rollout)
            } else {
                olderNotSeenOpen = true
            }
        }
        let seenPaths = Set((recent + older).map(\.file.path))

        // The budget goes to the sessions written last first, and to what
        // the rows say before the ledger's long reads. A rollout of a
        // gigabyte being read for the first time takes several passes, and
        // must not cost the others their state meanwhile. Before either go
        // the heads, which cost little and say whose each rollout is.
        recent.sort { $0.modified > $1.modified }
        var threads: [ThreadRollout] = []
        var rows: [(rollout: Rollout, meta: CachedMeta?)] = []
        var subagents: [(rollout: Rollout, session: String)] = []
        func readHead(of rollout: Rollout) -> CachedMeta? {
            let read = cachedMeta(of: rollout.file, size: rollout.size, modified: rollout.modified, budget: budget)
            threads.append(ThreadRollout(file: rollout.file, sessionId: read?.sessionId, tail: {
                try? cachedTail(of: rollout, budget: budget)
            }))
            return read
        }
        for rollout in recent {
            // A head never changes once it is written, so what an earlier
            // pass read of one still holds for the row when this pass could
            // not read it. As a thread it counts as anybody's.
            let meta = readHead(of: rollout) ?? headCache.last(for: rollout.file)
            // A spawned subagent gets its own rollout beside its parent's,
            // so one Codex run would otherwise fill the popover with rows
            // that share the project's name. Its prompts are answered in
            // the parent's terminal, which is why the parent's Approve
            // counts them (otherThreadMayBeAsking) and why the parent's row
            // speaks for them (askedBelow).
            if meta?.isSubagent != true {
                rows.append((rollout, meta))
            } else if let session = meta?.sessionId, isHeldOpen(rollout.file, by: holders) {
                subagents.append((rollout, session.lowercased()))
            }
        }
        for rollout in older { _ = readHead(of: rollout) }
        for file in context.rolloutsLeftOut where budget.hasTime { _ = sessionID(ofRollout: file, budget: budget) }

        let found = rows.compactMap { rollout, meta -> Found? in
            guard let parsed = status(of: rollout, now: now, budget: budget) else { return nil }
            let id = meta?.sessionId.flatMap(UUID.init(uuidString:))
                ?? fallbackId(for: rollout.file.lastPathComponent)
            let pid = holders?["\(id.uuidString.lowercased()).jsonl"]
            return Found(
                rollout: rollout, meta: meta, parsed: parsed, id: id, pid: pid,
                isServed: pid.map(context.processes.isCodexServer) ?? false)
        }
        // What a subagent asks shows in its parent's terminal and nowhere in
        // the parent's rollout, so nobody heard of it. The parent's row says
        // so. Only of one whose rollout a process still has open: what a dead
        // one asked is over.
        var askedBelow: [String: ParsedStatus] = [:]
        for (rollout, session) in subagents where askedBelow[session] == nil && budget.hasTime {
            guard let read = status(of: rollout, now: now, budget: budget), case .waitingApproval = read.status
            else { continue }
            askedBelow[session] = ParsedStatus(
                status: .waitingApproval(command: .unreadable(subagentAsksReason)), cwd: nil,
                attentionEventID: read.attentionEventID)
        }
        // One that waits writes nothing, so only a session that has stood
        // still is asked about, by the clock that stamped its rollout. For
        // however long it does: a call left open reads as idle after a while,
        // and what Codex asks waits as long as nobody answers.
        let clock = context.hostNow ?? now
        let busy = found.filter {
            $0.isServed && ($0.parsed.status.isActive || $0.parsed.isCallOpen)
                && clock.timeIntervalSince($0.rollout.modified) >= standsStill
        }.map(\.id)
        let waiting = busy.isEmpty ? [] : context.codexSessionsWaiting?(busy) ?? []

        let others = ThreadSet(threads, budget: budget)
        var sessions: [AgentSession] = []
        for row in found {
            let rollout = row.rollout, meta = row.meta, file = row.rollout.file
            var parsed = row.isServed ? row.parsed : weighingCells(row.parsed, of: file, budget: budget)
            if waiting.contains(row.id) {
                parsed = asked(in: rollout, read: parsed, now: now, budget: budget)
            }
            if case .waitingApproval = parsed.status {} else if let below = askedBelow[row.id.uuidString.lowercased()] {
                parsed = below
            }
            if !row.isServed, case .waitingApproval(let prompt) = parsed.status, prompt.offersApprove {
                let holdersUnknown = olderNotSeenOpen && !isHeldOpen(file, by: holders)
                if holdersUnknown || otherThreadMayBeAsking(file: file, sessionId: meta?.sessionId, among: others) {
                    parsed = ParsedStatus(
                        status: .waitingApproval(command: .unreadable(
                            holdersUnknown ? holdersUnknownReason : otherThreadReason)),
                        cwd: parsed.cwd, attentionEventID: parsed.attentionEventID)
                }
            }
            let projectPath = meta?.cwd.map(URL.workingDirectory)
            sessions.append(AgentSession(
                id: row.id,
                tool: .codex,
                projectName: projectPath?.lastPathComponent ?? "codex session",
                projectPath: projectPath,
                status: parsed.status,
                startedAt: rollout.created ?? rollout.modified,
                lastActivityAt: rollout.modified,
                pid: row.pid.flatMap { pid_t(processID: $0) },
                processAlive: row.pid != nil,
                attentionEventID: parsed.attentionEventID
            ))
        }
        // Every rollout in the window is kept read for cells, not only one
        // with a prompt: a remote mirror trims a long rollout's middle away,
        // and a ledger that kept pace with its growth has already read what
        // the trim removes.
        for rollout in recent where budget.hasTime {
            _ = CodexCellLedger.mayHaveRunningCell(rollout.file, budget: budget)
        }
        // The enumerator hands back real paths (/private/var for /var), so
        // the root is offered in both spellings or a root under a symlinked
        // directory would never match its own entries. Foundation's
        // resolvingSymlinksInPath() is no use here: it strips /private
        // again, back to the spelling that does not match.
        let scanned = [root.path, realPath(root.path) ?? root.path]
        tailCache.retain(paths: seenPaths, under: scanned)
        headCache.retain(paths: seenPaths.union(context.rolloutsLeftOut.map(\.path)), under: scanned)
        reviewerCache.retain(paths: seenPaths, under: scanned)
        CodexCellLedger.retain(paths: seenPaths, under: scanned)
        readings.withLock { kept in
            kept = kept.filter { path, _ in
                seenPaths.contains(path) || !scanned.contains { path.hasPrefix($0 + "/") }
            }
        }
        return sessions.sorted { $0.startedAt > $1.startedAt }
    }

    /// The longest working directory kept (Linux's PATH_MAX, the longer of
    /// the two), and the longest session id, which is a UUID. Both are held
    /// for as long as the rollout is and gone over at every pass, and a
    /// head may run to a megabyte.
    private nonisolated static let maxDirectoryBytes = 4096
    private nonisolated static let maxSessionIDBytes = 128

    /// A rollout's session_meta, read once per file version, or nil when the
    /// pass had nothing left to read it with or the file could not be read.
    /// That says nothing of the rollout and is not remembered.
    private nonisolated static func cachedMeta(
        of file: URL, size: Int, modified: Date, budget: CodexCellLedger.Budget
    ) -> CachedMeta? {
        try? headCache.value(
            for: file, size: size, modified: modified,
            compute: {
                try autoreleasepool {
                    let raw = CodexSessionParser.meta(head: try headText(of: file) { bytes in
                        try pay(bytes, from: budget, free: headBytes)
                    })
                    return CachedMeta(
                        cwd: raw.cwd.flatMap { $0.utf8.count <= maxDirectoryBytes ? $0 : nil },
                        sessionId: raw.sessionId.flatMap { $0.utf8.count <= maxSessionIDBytes ? $0 : nil },
                        isSubagent: raw.isSubagent)
                }
            }
        )
    }

    /// The usual tail, read once per file version (see `tail(of:budget:)`).
    private nonisolated static func cachedTail(
        of rollout: Rollout, budget: CodexCellLedger.Budget
    ) throws -> String? {
        try tailCache.value(
            for: rollout.file, size: rollout.size, modified: rollout.modified,
            compute: { .some(try tail(of: rollout.file, budget: budget)) }) ?? nil
    }

    /// The session a rollout's session_meta names: its own id for a thread
    /// a person started, and the root session's for every subagent under
    /// it, however deeply nested. Nil when the head was not read.
    fileprivate nonisolated static func sessionID(ofRollout file: URL, budget: CodexCellLedger.Budget) -> String? {
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return cachedMeta(
            of: file, size: values?.fileSize ?? 0,
            modified: values?.contentModificationDate ?? .distantPast, budget: budget)?.sessionId
    }

    /// The same for one of the context's `rolloutsLeftOut`, as the last pass
    /// over its home read it. Nil when that did not get to it. Reads nothing.
    nonisolated static func knownSession(ofRollout file: URL) -> String? {
        headCache.last(for: file)?.sessionId
    }

    /// One rollout that may be another thread of a session.
    struct ThreadRollout {
        let file: URL
        /// The session its session_meta names, nil when unreadable.
        let sessionId: String?
        /// Its tail, read only if the thread turns out to matter.
        let tail: () -> String?
    }

    nonisolated static let otherThreadReason =
        "A Codex subagent in this session may be asking too, and SwarmBar cannot tell which request is on screen. Review it in the terminal."

    nonisolated static let holdersUnknownReason =
        "SwarmBar could not check which Codex sessions are still open, and an older one may be asking too. Review it in the terminal."

    /// Whether a live process has `file` open, as `holders` (the answer of
    /// ProcessFacts.codexPidsBySessionSuffix) names them. Nobody is seen to
    /// when the look failed.
    ///
    /// Codex keeps a thread's rollout open for as long as the thread lives,
    /// so one nobody has open belongs to no thread that could be asking.
    /// Its age says nothing of the kind. A prompt left waiting is exactly
    /// what stops a rollout from being written, and leaving out every
    /// rollout untouched for eight hours hid a subagent that had asked the
    /// evening before: the parent's one fresh escalation passed for the
    /// only request, and the `y` meant for it approved the subagent's.
    ///
    /// That an old rollout is not seen open says something only when the
    /// same look did see the one with the request, which is open for as long
    /// as it waits. A look can answer and still miss all there is under a
    /// home. With an accent in the path lsof spelled it differently from
    /// what was asked for, and the old subagent was nobody's once more.
    nonisolated static func isHeldOpen(_ file: URL, by holders: [String: Int]?) -> Bool {
        // The same 42 characters TerminalFocuser.codexPids keys by.
        holders?[String(file.lastPathComponent.suffix(42)).lowercased()] != nil
    }

    /// Whether a thread of the session `file` belongs to, other than
    /// `file` itself, may have a prompt on screen.
    ///
    /// Codex gives every subagent its own rollout, and its prompts appear
    /// in the terminal of the session that spawned it, where the `y` meant
    /// for the parent's request answers whichever prompt is in front. So
    /// the parent's one waiting escalation is the one on screen only when
    /// no thread of the same session may be asking. A thread belongs to the
    /// session its session_meta names (the root's id, for subagents nested
    /// at any depth), and a rollout whose session cannot be read may belong
    /// to any. Attribution never rests on the spawn call, which is
    /// answered as soon as the subagent starts and can sit turns back.
    ///
    /// `threads` holds every rollout in the discovery window, and every
    /// older one a live process has open (isHeldOpen).
    nonisolated static func otherThreadMayBeAsking(
        file: URL, sessionId: String?, among threads: ThreadSet
    ) -> Bool {
        let me = file.standardizedFileURL.path
        return threads.candidates(for: sessionId).contains { index in
            threads.paths[index] != me && threads.mayBeAsking(index)
        }
    }

    /// How many threads one pass weighs. Past it every thread not yet
    /// weighed counts as possibly asking.
    nonisolated static let maxThreadVerdicts = 256

    /// The rollouts one pass weighs as other threads, each weighed at most
    /// once however many rows ask about it.
    ///
    /// Every waiting row used to weigh every rollout that might be its
    /// thread from scratch, a tail parse and perhaps a 4 MB read each time,
    /// so a pass cost rows times threads. Whoever owns a home chooses both
    /// numbers, and on a remote host a home full of crafted rollouts held
    /// the poll for every user of the host. Now threads are grouped by the
    /// session they name, each verdict is kept for the rest of the pass,
    /// and no more than `maxThreadVerdicts` are worked out: the rest read
    /// as possibly asking, which takes Approve away rather than costing
    /// more. Only the rows of the home that holds those rollouts lose it.
    final class ThreadSet {
        let threads: [ThreadRollout]
        let budget: CodexCellLedger.Budget
        /// Each thread's standardized path, worked out once.
        let paths: [String]
        private let bySession: [String: [Int]]
        private let unattributed: [Int]
        private var verdicts: [Int: Bool] = [:]

        nonisolated init(_ threads: [ThreadRollout], budget: CodexCellLedger.Budget = CodexCellLedger.Budget()) {
            self.threads = threads
            self.budget = budget
            paths = threads.map { $0.file.standardizedFileURL.path }
            var bySession: [String: [Int]] = [:]
            var unattributed: [Int] = []
            for (index, thread) in threads.enumerated() {
                if let session = thread.sessionId?.lowercased() {
                    bySession[session, default: []].append(index)
                } else {
                    unattributed.append(index)
                }
            }
            self.bySession = bySession
            self.unattributed = unattributed
        }

        /// The threads that may belong to `sessionId`: its own and every
        /// one whose session cannot be read, or all of them when the
        /// session itself is unknown.
        nonisolated func candidates(for sessionId: String?) -> [Int] {
            guard let session = sessionId?.lowercased() else { return Array(threads.indices) }
            return (bySession[session] ?? []) + unattributed
        }

        nonisolated func mayBeAsking(_ index: Int) -> Bool {
            if let known = verdicts[index] { return known }
            guard verdicts.count < CodexMonitor.maxThreadVerdicts, budget.hasTime else { return true }
            let thread = threads[index]
            let verdict = autoreleasepool {
                CodexMonitor.threadMayBeAsking(thread.file, tail: thread.tail(), budget: budget)
            }
            verdicts[index] = verdict
            return verdict
        }
    }

    /// Whether one thread may be asking, from its tail and, when that does
    /// not reach its current turn, from the widest tail read anywhere.
    ///
    /// A turn that ended, or one read whole with nothing waiting, speaks
    /// only for that turn's calls. A code-mode cell the thread started
    /// earlier, further back than the tail, can still be running and
    /// asking, so a thread reads as quiet only when CodexCellLedger has read
    /// all of it and found no cell running.
    fileprivate nonisolated static func threadMayBeAsking(
        _ file: URL, tail: String?, budget: CodexCellLedger.Budget
    ) -> Bool {
        guard let tail else { return true }
        var verdict = CodexSessionParser.mayBeAsking(tail: tail, fromStart: false)
        if verdict == nil {
            // The wider read comes out of the pass's budget too, so a pass
            // of threads that all need one stays bounded.
            guard let wider = try? text(of: file, startingAt: ClaudeCodeMonitor.maxTailBytes, budget: budget)
            else { return true }
            verdict = CodexSessionParser.mayBeAsking(tail: wider.text, fromStart: wider.fromStart)
        }
        guard verdict == false else { return true }
        return CodexCellLedger.mayHaveRunningCell(file, budget: budget)
    }

    /// realpath(3): every symlink resolved, /private prefix kept, which is
    /// how FileManager.enumerator spells the paths it returns.
    nonisolated static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Enough of the file to contain its first line, which is session_meta.
    ///
    /// This used to be a flat 16 KB, on the assumption that a metadata line
    /// is small. Codex now embeds `base_instructions` in it, and every
    /// rollout on the machine where this was found had a session_meta line
    /// of about 18.9 KB. All of them therefore parsed as no cwd and no
    /// session id, which is why Codex rows showed as "codex session" with
    /// no project path, and why the subagent flag that rides the same line
    /// never registered.
    ///
    /// So the window grows until it holds a complete first line rather than
    /// guessing a size that a tool is free to outgrow again. The cap stops
    /// a rollout with no newline at all from being read into memory whole.
    nonisolated static let maxHeadBytes = 1 << 20
    /// The first window, which a real session_meta fits in.
    private nonisolated static let headBytes = 32 << 10

    nonisolated static func headText(of file: URL) -> String {
        (try? headText(of: file, paying: { _ in })) ?? ""
    }

    /// `paying` is asked before each window is read, with its size, and what
    /// it throws ends the look, as does a file that cannot be read. A NUL
    /// ends it like a newline: it is a hole in a remote mirror, and no
    /// record runs through one.
    private nonisolated static func headText(of file: URL, paying: (Int) throws -> Void) throws -> String {
        var window = headBytes
        try paying(window)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: window), !chunk.isEmpty {
            data.append(chunk)
            if chunk.contains(UInt8(ascii: "\n")) || chunk.contains(0) { break }
            window = min(window * 2, maxHeadBytes - data.count)
            guard window > 0 else { break }
            try paying(window)
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// rollout-<timestamp>-<uuid>.jsonl: the trailing 36 characters of the
    /// stem are the uuid.
    private nonisolated static func fallbackId(for filename: String) -> UUID {
        let stem = filename.replacingOccurrences(of: ".jsonl", with: "")
        if stem.count >= 36, let id = UUID(uuidString: String(stem.suffix(36))) {
            return id
        }
        return UUID()
    }
}

/// What a Codex session asks, read from its rollout as somebody answers.
///
/// The row is a poll behind the rollout. In the seconds between, the call
/// it showed can be answered at the terminal and another escalation take
/// its place, and an answer that went by the row would approve that one
/// unseen. So one goes out only while the rollout, read again, still has
/// exactly the request the row showed waiting (WaitingCall.isWhat). The
/// parser refuses to name one when more than one escalation waits, when a
/// call it cannot read waits beside it, when a code-mode cell anywhere in
/// the rollout (CodexCellLedger) has yielded and not been reported over, or
/// when the text read does not reach back to the turn's start. So a match
/// means that this request waits and no other does. Whether its prompt is
/// the one in front no rollout says: Codex's own server is asked about that
/// next, or the screen (CodexServer, CodexPromptScreen).
enum CodexAnswerCheck {
    /// `waiting` for a row of a host, from its mirror: files and processes of
    /// one snapshot, and only ones that snapshot read. The row's id names the
    /// home too, so at most one of `homes` holds the session.
    nonisolated static func remoteWaiting(
        sessionID: UUID, hostID: UUID, homes: [String], mirror: RemoteMirror, now: Date = .now,
        budget: CodexCellLedger.Budget = CodexCellLedger.Budget()
    ) -> WaitingCall? {
        mirror.betweenSnapshots { read in
            for home in homes {
                guard let local = mirror.home(home), let processes = mirror.processes(ofHome: home),
                      let thread = threads(in: local).first(where: {
                          RemoteIdentity.sessionID(hostID: hostID, home: home, localID: $0) == sessionID
                      })
                else { continue }
                guard RemoteStateVouch.vouches(
                    read, home: home, tool: .codex, localID: thread,
                    sessionOfRollout: { mirror.local($0).flatMap(CodexMonitor.knownSession(ofRollout:)) })
                else { return nil }
                let codexHome = (home.hasSuffix("/") ? String(home.dropLast()) : home) + "/.codex"
                return waiting(
                    sessionID: thread, home: local, codexHome: URL(fileURLWithPath: codexHome, isDirectory: true),
                    processes: processes, now: now, budget: budget)
            }
            return nil
        }
    }

    /// The request the session's rollout has waiting now, read fresh rather
    /// than from the discovery cache, or nil when it has none or the
    /// rollout cannot be found.
    ///
    /// The session's other threads are read again too: a subagent asking in
    /// the same terminal leaves the parent's request unreadable here, as in
    /// discovery (CodexMonitor.otherThreadMayBeAsking). Rollouts older than
    /// the discovery window count while a process has them open, which
    /// `processes` is asked afresh. That look takes a moment, so nothing
    /// found before it is relied on: the rollouts are listed, and the
    /// session's own is read, after it.
    ///
    /// None of that where Codex's own server has the session
    /// (CodexMonitor.parsedStatus). What is named here is then only what
    /// the row showed, and the server says whether that is what waits. Such
    /// a session is never typed at. `budget`
    /// is for everything the press reads. `codexHome` is where the session's
    /// own machine keeps `home`'s Codex files, which is not where they are
    /// read when that is a mirror.
    nonisolated static func waiting(
        sessionID: UUID, home: URL = FileManager.default.homeDirectoryForCurrentUser, codexHome: URL? = nil,
        processes: any ProcessFacts = LocalProcessFacts(), now: Date = .now,
        budget: CodexCellLedger.Budget = CodexCellLedger.Budget()
    ) -> WaitingCall? {
        let root = home.appendingPathComponent(".codex/sessions")
        let holders = processes.codexPidsBySessionSuffix(sessionsRoot: root.path)
        let isServed = holders?["\(sessionID.uuidString.lowercased()).jsonl"].map(processes.isCodexServer) ?? false
        guard let found = rollouts(of: sessionID, under: root, now: now) else { return nil }
        let file = found.own
        guard let read = try? CodexMonitor.text(
                  of: file, startingAt: ClaudeCodeMonitor.tailBytes, budget: budget, free: ClaudeCodeMonitor.tailBytes),
              let parsed = CodexMonitor.parsedStatus(
                  of: file, tail: read.text, fromStart: read.fromStart, now: now, budget: budget,
                  isServed: isServed),
              case .waitingApproval(let prompt) = parsed.status
        else { return nil }
        guard prompt.offersApprove else { return WaitingCall(prompt: prompt) }
        let asked = parsed.codexCall.flatMap { call in
            call.folder.map { folder in
                WaitingCall.Asked.codex(CodexServer.Request(
                    codexHome: codexHome ?? home.appendingPathComponent(".codex"),
                    threadID: sessionID.uuidString, callID: call.callID, command: call.command, directory: folder))
            }
        }
        let call = WaitingCall(prompt: prompt, asked: asked, eventID: parsed.attentionEventID)
        guard !isServed else { return call }
        let held = found.older.filter { CodexMonitor.isHeldOpen($0, by: holders) }
        guard held.count == found.older.count || CodexMonitor.isHeldOpen(file, by: holders)
        else { return .unreadable(CodexMonitor.holdersUnknownReason) }
        // Fresh tails, never the discovery cache's.
        let threads = (found.others + held).map { other in
            CodexMonitor.ThreadRollout(
                file: other, sessionId: CodexMonitor.sessionID(ofRollout: other, budget: budget),
                tail: { try? CodexMonitor.tail(of: other, budget: budget) })
        }
        if CodexMonitor.otherThreadMayBeAsking(
            file: file, sessionId: sessionID.uuidString, among: CodexMonitor.ThreadSet(threads, budget: budget)) {
            return .unreadable(CodexMonitor.otherThreadReason)
        }
        return call
    }

    /// The threads with a rollout in `home`, by the id each file's name ends
    /// in.
    private nonisolated static func threads(in home: URL) -> [UUID] {
        guard let files = FileManager.default.enumerator(
            at: home.appendingPathComponent(".codex/sessions"), includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { file in
            guard let name = (file as? URL)?.lastPathComponent, name.hasPrefix("rollout-"), name.hasSuffix(".jsonl")
            else { return nil }
            return UUID(uuidString: String(name.dropLast(6).suffix(36)))
        }
    }

    /// The rollout of `sessionID`, every other written inside the discovery
    /// window, and the ones older than that. Nil when the session has none,
    /// or two: rollouts claiming one session cannot say which is asking.
    private nonisolated static func rollouts(
        of sessionID: UUID, under root: URL, now: Date
    ) -> (own: URL, others: [URL], older: [URL])? {
        let suffix = "\(sessionID.uuidString.lowercased()).jsonl"
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        var own: URL?
        var others: [URL] = [], older: [URL] = []
        for case let file as URL in enumerator
        where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
            guard !file.lastPathComponent.lowercased().hasSuffix(suffix) else {
                guard own == nil else { return nil }
                own = file
                continue
            }
            let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let written, now.timeIntervalSince(written) < CodexMonitor.discoveryWindow {
                others.append(file)
            } else {
                older.append(file)
            }
        }
        return own.map { ($0, others, older) }
    }
}
