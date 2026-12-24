import Darwin
import Foundation

/// Whether a Codex rollout may have a code-mode cell still running, judged
/// from the whole file rather than from the tail discovery reads.
///
/// A cell that yields is answered "Script running with cell ID N" while its
/// program runs on, so a later call inside it can put a prompt on screen
/// with no record of its own, and it outlives the turn that started it.
/// The parser counts such a cell only when the yield is in the text it is
/// given: a 64 KB tail, or 4 MB when that tail does not reach the turn's
/// start. A cell that yielded further back was simply not there, so a tail
/// holding the current turn's start named a harmless escalation as the only
/// request while `y` answered the cell's prompt, and a subagent whose turn
/// had ended read as asking nothing.
///
/// So before a request is named exact, every record of the rollout is
/// accounted for here. Rollouts only grow, so a file is read once from its
/// start and after that only for what was appended, with the cells found so
/// far kept beside the offset read to. Only lines that can carry a cell are
/// parsed: the yield and completion outputs open "Script ", and the `wait`
/// calls name a `cell_id`. Codex writes its records with a JSON encoder that
/// never escapes ASCII, so both appear as plain bytes, and every other line
/// is passed over by a byte search. Cells are read by the parser's own rule
/// (CodexSessionParser.CodeModeCells), so the two passes cannot disagree.
///
/// "No cell running" is said only when every complete line was read. Short
/// of that the answer is "may be": a file past the ceiling, a line past its
/// own, a line that does not parse, a NUL (a hole in a remote mirror where
/// the helper shipped nothing, or the mirror trimmed before this read it),
/// a read that fails, or a pass that ran out of its budget. Progress
/// already made is kept, so a spent budget only puts the answer off to a
/// later pass.
///
/// On its way through it also notes the reviewer each turn_context names,
/// which CodexMonitor.latestReviewer would otherwise look for backwards
/// through the same bytes every time the file grew.
enum CodexCellLedger {
    /// Past this a rollout is not read for cells, and a row on it never
    /// offers Approve. The largest seen on the machine where this was
    /// written was 1.3 GB.
    nonisolated static let maxFileBytes: UInt64 = 2 << 30
    /// A single line longer than this cannot be weighed.
    nonisolated static let maxLineBytes = 64 << 20
    /// What one discovery pass, or one press, may read of its rollouts in
    /// all, past the tail and head each keeps cached.
    nonisolated static let passBudgetBytes = 256 << 20
    /// How long it may go on starting to read more. A pass over an honest
    /// home takes a fraction of a second.
    nonisolated static let passBudgetSeconds: TimeInterval = 5
    /// Cells and pending waits held per file. A rollout holding more is
    /// "may be" for good.
    nonisolated static let maxTrackedIDs = 4096
    private nonisolated static let chunkBytes = 1 << 20

    /// What a pass may still read, in bytes and in time. Shared by every
    /// file of one pass, for the ledger and for everything else CodexMonitor
    /// reads. The first window of a rollout's tail and of its head, which
    /// every rollout has, costs only the time.
    ///
    /// The time is there because bytes do not bound it. A megabyte of records
    /// takes anything from a hundredth of a second to most of one to parse,
    /// as whoever wrote them likes, and a host's homes are read one after
    /// another: one home's pass is what every other home waits for. It is
    /// looked at before each read and not during one, so what a single read
    /// can cost is held to its size as well (CodexRecord,
    /// CodexMonitor.minRecordBytes).
    ///
    /// The clock starts at the first read and not when the pass does. Before
    /// that a pass on this Mac asks lsof which rollouts are open and walks
    /// the directory. Counted in, a look that took longer than the time there
    /// is (lsof waits on a share that cannot be reached) left every pass
    /// none to read with, and no session here ever said what it was doing.
    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private let bytes: Int
        private var remaining: Int
        private let seconds: TimeInterval
        private let uptime: @Sendable () -> TimeInterval
        /// When the time is up, once the clock has started.
        private var deadline: TimeInterval?

        /// `uptime` is the time this Mac has been awake, so a pass that a
        /// sleep interrupts does not wake up out of time.
        nonisolated init(
            bytes: Int = CodexCellLedger.passBudgetBytes, seconds: TimeInterval = CodexCellLedger.passBudgetSeconds,
            uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) {
            self.bytes = bytes
            remaining = bytes
            self.seconds = seconds
            self.uptime = uptime
        }

        /// What has been taken so far.
        nonisolated var spent: Int {
            lock.lock()
            defer { lock.unlock() }
            return bytes - remaining
        }

        /// Whether another read may start. Asked before each, so the first
        /// to ask starts the clock.
        nonisolated var hasTime: Bool {
            let now = uptime()
            lock.lock()
            defer { lock.unlock() }
            let end = deadline ?? now + seconds
            deadline = end
            return now < end
        }

        /// Takes `wanted` bytes if they are all left and there is time to
        /// read them, else nothing.
        nonisolated func take(_ wanted: Int) -> Bool {
            guard hasTime else { return false }
            lock.lock()
            defer { lock.unlock() }
            guard wanted <= remaining else { return false }
            remaining -= wanted
            return true
        }
    }

    private struct Entry {
        var device: UInt64
        var inode: UInt64
        /// Where the next unread line starts.
        var offset: UInt64
        var cells = CodexSessionParser.CodeModeCells()
        /// The reviewer named by the newest turn_context before `offset`
        /// that names one.
        var reviewer: String?
        /// Something was met that can never be weighed in this file.
        var poisoned = false
        /// The file's first bytes and the bytes just before `offset`, as
        /// read. A rollout only grows, so both stay put; when either has
        /// changed the file was rewritten under its name, and what was read
        /// says nothing about it.
        var head: [UInt8] = []
        var anchor: [UInt8] = []
        /// Where the read stopped at a NUL. Until a byte is written there
        /// nothing past it can be read, and it is not read again.
        var holeAt: UInt64?
    }

    private nonisolated static let anchorBytes = 256

    /// `count` bytes at `offset`, or nil when they cannot all be read.
    nonisolated static func bytes(_ fd: Int32, at offset: UInt64, count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        guard count > 0 else { return out }
        let got = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return got == count ? out : nil
    }

    /// Whether what `entry` read is still the start of the file.
    private nonisolated static func stillHolds(_ entry: Entry, fd: Int32) -> Bool {
        guard entry.offset > 0 else { return true }
        return bytes(fd, at: 0, count: entry.head.count) == entry.head
            && bytes(fd, at: entry.offset - UInt64(entry.anchor.count), count: entry.anchor.count) == entry.anchor
    }

    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: Entry] = [:]
    }

    private nonisolated static let store = Store()

    /// What earlier passes read of the file open at `fd`, or nil when they
    /// read nothing or the file has since been rewritten under its name.
    private nonisolated static func known(_ path: String, fd: Int32, info: stat) -> Entry? {
        store.lock.lock()
        let entry = store.entries[path]
        store.lock.unlock()
        guard let entry, entry.device == UInt64(bitPattern: Int64(info.st_dev)), entry.inode == UInt64(info.st_ino),
              entry.offset > UInt64(info.st_size) || stillHolds(entry, fd: fd)
        else { return nil }
        return entry
    }

    /// Where the lines earlier passes did not reach start in the file open at
    /// `fd`, and the reviewer the newest turn_context before them names. Nil
    /// when nothing was read. Reads only what shows the file is the same.
    nonisolated static func reviewerSoFar(
        in file: URL, fd: Int32, info: stat
    ) -> (reviewer: String?, unreadFrom: Int)? {
        guard let entry = known(file.path, fd: fd, info: info), entry.offset <= UInt64(info.st_size) else { return nil }
        return (entry.reviewer, Int(entry.offset))
    }

    /// Whether `file` may have a code-mode cell running: true unless every
    /// complete line of it has been read and no cell is left running.
    nonisolated static func mayHaveRunningCell(_ file: URL, budget: Budget) -> Bool {
        let path = file.path
        guard let handle = try? FileHandle(forReadingFrom: file) else { return true }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0
        else { return true }
        let size = UInt64(info.st_size)
        let device = UInt64(bitPattern: Int64(info.st_dev))
        let inode = UInt64(info.st_ino)
        guard size <= maxFileBytes else { return true }

        let fd = handle.fileDescriptor
        var current = known(path, fd: fd, info: info) ?? Entry(device: device, inode: inode, offset: 0)
        // Shorter than what was read: a mirror being trimmed in place. What
        // was read came from the same append-only rollout, so it is kept,
        // but nothing is said until the file is whole again.
        guard current.offset <= size else { return true }
        if let hole = current.holeAt {
            // A mirror's hole stays one until the file is rewritten, so the
            // megabyte before it is not read again every pass.
            if hole < size, bytes(fd, at: hole, count: 1) == [0] { return true }
            current.holeAt = nil
        }

        var settled = read(handle, size: size, into: &current, budget: budget)
        if current.offset > 0 {
            let count = Int(min(UInt64(anchorBytes), current.offset))
            // Only from the first line: a remote mirror's trim keeps that
            // line and zeroes what follows it.
            let head = current.head.isEmpty
                ? bytes(fd, at: 0, count: count).map { first in
                    Array(first.prefix { $0 != UInt8(ascii: "\n") })
                }
                : current.head
            let anchor = bytes(fd, at: current.offset - UInt64(count), count: count)
            if let head, let anchor {
                current.head = head
                current.anchor = anchor
            } else {
                // Nothing to check the next read against, so it starts over.
                current = Entry(device: device, inode: inode, offset: 0)
                settled = false
            }
        }
        store.lock.lock()
        store.entries[path] = current
        store.lock.unlock()
        return !settled || current.poisoned || !current.cells.running.isEmpty
    }

    /// Reads `entry` forward from its offset to the last complete line,
    /// applying every line that can carry a cell. True when it got there
    /// with nothing left it could not weigh.
    private nonisolated static func read(
        _ handle: FileHandle, size: UInt64, into entry: inout Entry, budget: Budget
    ) -> Bool {
        if entry.poisoned { return false }
        do {
            try handle.seek(toOffset: entry.offset)
        } catch {
            return false
        }
        var pending = [UInt8]()
        var position = entry.offset
        while position < size {
            let wanted = Int(min(UInt64(chunkBytes), size - position))
            guard budget.take(wanted) else { return false }
            // Foundation's copy goes at once, not at the end of the pass,
            // which may read a quarter of a gigabyte.
            guard let chunk = autoreleasepool(invoking: { try? handle.read(upToCount: wanted) }), !chunk.isEmpty
            else { return false }
            position += UInt64(chunk.count)
            pending.append(contentsOf: chunk)

            var lineStart = 0
            let outcome: LineOutcome = pending.withUnsafeBytes { raw in
                while lineStart < raw.count {
                    guard let newline = index(of: UInt8(ascii: "\n"), in: raw, from: lineStart) else {
                        // The line still arriving: a NUL in it is a hole
                        // now, and a mirror's can run for megabytes with no
                        // newline, so it is not read to the end first.
                        let rest = UnsafeRawBufferPointer(rebasing: raw[lineStart...])
                        if let nul = index(of: 0, in: rest, from: 0) { return .hole(at: nul) }
                        break
                    }
                    let line = UnsafeRawBufferPointer(rebasing: raw[lineStart..<newline])
                    switch weigh(line, into: &entry) {
                    case .weighed:
                        lineStart = newline + 1
                        entry.offset += UInt64(line.count + 1)
                    case let other:
                        return other
                    }
                }
                return .weighed
            }
            switch outcome {
            case .weighed:
                break
            case .hole(let at):
                // `at` counts from the start of the line being weighed,
                // which is where `offset` stands.
                entry.holeAt = entry.offset + UInt64(at)
                return false
            case .unreadable:
                entry.poisoned = true
                return false
            }
            if entry.cells.tracked > maxTrackedIDs {
                entry.poisoned = true
                return false
            }
            pending.removeFirst(lineStart)
            if pending.count > maxLineBytes {
                entry.poisoned = true
                return false
            }
        }
        // A last line still being written may be a yield on its way in.
        return pending.withUnsafeBytes { !mayCarryCell($0) && index(of: 0, in: $0, from: 0) == nil }
    }

    private enum LineOutcome {
        case weighed
        /// A NUL, this far into the line: bytes nobody wrote, so nothing can
        /// be said past it yet.
        case hole(at: Int)
        /// A line that should be read and cannot be.
        case unreadable
    }

    private nonisolated static func weigh(
        _ line: UnsafeRawBufferPointer, into entry: inout Entry
    ) -> LineOutcome {
        if let nul = index(of: 0, in: line, from: 0) { return .hole(at: nul) }
        if contains(turnContextMarker, in: line), let reviewer = reviewer(in: line) { entry.reviewer = reviewer }
        guard mayCarryCell(line) else { return .weighed }
        // What a record is parsed into goes with it, not at the end of the
        // pass: it takes seven times the room of one that lists small values.
        return autoreleasepool {
            guard let record = CodexRecord.parse(line) else { return .unreadable }
            if record["type"] as? String == "response_item",
               let payload = record["payload"] as? [String: Any] {
                entry.cells.apply(payload)
            }
            return .weighed
        }
    }

    private nonisolated static let markers: [[UInt8]] = [Array("Script ".utf8), Array("cell_id".utf8)]

    /// In every turn_context record. Quoted in another record's text it
    /// carries a backslash before each quote, so few other lines hold it.
    nonisolated static let turnContextMarker = Array("\"turn_context\"".utf8)

    /// The reviewer `line` names when it is a turn_context that names one.
    /// Cut short, past any real name, since it is kept for as long as the
    /// rollout is.
    nonisolated static func reviewer(in line: some Collection<UInt8>) -> String? {
        autoreleasepool {
            CodexSessionParser.reviewer(inTurnContext: Substring(String(decoding: line, as: UTF8.self)))
                .map { String(decoding: $0.utf8.prefix(64), as: UTF8.self) }
        }
    }

    private nonisolated static func mayCarryCell(_ line: UnsafeRawBufferPointer) -> Bool {
        markers.contains { contains($0, in: line) }
    }

    nonisolated static func contains(_ marker: [UInt8], in raw: UnsafeRawBufferPointer) -> Bool {
        guard let base = raw.baseAddress, !raw.isEmpty else { return false }
        return marker.withUnsafeBytes { memmem(base, raw.count, $0.baseAddress, $0.count) != nil }
    }

    /// Where `byte` first stands in `raw` at or after `start`.
    nonisolated static func index(of byte: UInt8, in raw: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard let base = raw.baseAddress, start < raw.count else { return nil }
        guard let found = memchr(base + start, Int32(byte), raw.count - start) else { return nil }
        return base.distance(to: UnsafeRawPointer(found))
    }

    /// Drops what is held for files no longer in a discovery window, only
    /// beneath the roots that pass scanned, as TailCache.retain does.
    nonisolated static func retain(paths: Set<String>, under roots: [String]) {
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        store.lock.lock()
        store.entries = store.entries.filter { path, _ in
            paths.contains(path) || !prefixes.contains { path.hasPrefix($0) }
        }
        store.lock.unlock()
    }
}
