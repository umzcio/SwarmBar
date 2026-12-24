import Foundation

/// Whole-file reads with a ceiling. Monitors read agent state from this Mac
/// and from a remote host's mirror alike, and the mirror's files take the
/// logical size the remote host names: a sparse file of tens of gigabytes
/// costs the host nothing to name and would cost a whole-file read all of
/// it. Every whole-file read of agent state goes through here instead.
///
/// What a file holds is as much its owner's to choose as how much, and some
/// of it costs far more to handle than to write. So the JSON in one is
/// parsed (`json`), and the names in it compared or looked up (`name`,
/// `path`), only within bounds that keep the work in step with the bytes.
enum BoundedRead {
    /// The helper's own ceiling for a file it ships whole (WHOLE_MAX_BYTES
    /// in swarmbar-helper.py). A JSON index or summary past it is not one an
    /// agent wrote, and the helper would never have shipped it.
    nonisolated static let wholeFileLimit = 16 * 1024 * 1024

    /// Bytes one pass over a home may still read, shared by every file of
    /// it. The ceiling above bounds one read, and a home can hold any number
    /// of files at it, or name one of them any number of times.
    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int

        nonisolated init(bytes: Int) {
            left = bytes
        }

        nonisolated var remaining: Int {
            lock.withLock { left }
        }

        /// Takes `wanted` bytes if they are all left, else nothing, so one
        /// file too large for what remains costs the smaller ones after it
        /// nothing.
        nonisolated func take(_ wanted: Int) -> Bool {
            lock.withLock {
                guard wanted <= left else { return false }
                left -= wanted
                return true
            }
        }
    }

    enum Outcome {
        case data(Data)
        /// Missing, not a regular file, over the limit, or unreadable.
        case unreadable
        /// Not looked at: the pass had too few bytes left for it. Never to
        /// be taken for a file that is not there.
        case overBudget
    }

    /// The file's bytes, or nil when it cannot be read, is not a regular
    /// file, or holds more than `limit` bytes. The size is checked on the
    /// open descriptor, and the read itself stops one byte past the limit,
    /// so a file that grows in between is still refused rather than loaded.
    nonisolated static func data(of url: URL, limit: Int = wholeFileLimit) -> Data? {
        guard case .data(let data) = read(url, limit: limit, budget: nil) else { return nil }
        return data
    }

    /// `data(of:limit:)`, drawing the file's size from `budget` before any
    /// of it is read.
    nonisolated static func read(_ url: URL, limit: Int = wholeFileLimit, budget: Budget?) -> Outcome {
        // Non-blocking, so a FIFO planted where a file belongs cannot hang
        // the open; it is then refused as not a regular file.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= off_t(limit)
        else { return .unreadable }
        if let budget, !budget.take(Int(info.st_size)) { return .overBudget }
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data(), data.count <= limit
        else { return .unreadable }
        return .data(data)
    }

    /// The whole lines a file ends in: those in its last `start` bytes, or
    /// in twice as many for as long as one line fills them, as far back as
    /// ClaudeCodeMonitor.maxTailBytes. ClaudeCodeMonitor.tail of the same
    /// file, with what a pass over a home needs besides: each stretch is
    /// drawn from `budget` before it is read, and none is read twice; a FIFO
    /// is refused, not waited on; and the lines are handed over as the bytes
    /// they are, since in text of that length merely looking for a line
    /// break can take minutes (see `name`).
    nonisolated static func tail(
        of url: URL, startingAt start: Int = ClaudeCodeMonitor.tailBytes, budget: Budget? = nil
    ) -> Outcome {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
        let size = Int(info.st_size), most = min(size, ClaudeCodeMonitor.maxTailBytes)
        var window = min(start, most)
        var held = Data()
        while true {
            let front = window - held.count
            if let budget, !budget.take(front) { return .overBudget }
            guard (try? handle.seek(toOffset: UInt64(size - window))) != nil,
                  let read = try? handle.read(upToCount: front) ?? Data(), read.count == front
            else { return .unreadable }
            held = read + held
            if window == size { return .data(held) }
            // Whatever comes before the first line break is the end of a
            // line that began earlier. With nothing after it, one line runs
            // on past the front of the window.
            let end = held.withUnsafeBytes { bytes in
                memchr(bytes.baseAddress!, Int32(UInt8(ascii: "\n")), bytes.count)
                    .map { bytes.baseAddress!.distance(to: UnsafeRawPointer($0)) }
            }
            if let end, end + 1 < held.count { return .data(held.dropFirst(end + 1)) }
            guard window < most else { return .unreadable }
            window = min(2 * window, most)
        }
    }

    /// The lines that can hold a record, newest first.
    ///
    /// The logs read here hold one JSON object a line, so a line that opens
    /// with anything else, or is too short to say what it records, is passed
    /// over unparsed. Having the parser refuse it takes a microsecond, and
    /// the end of a file can hold two million. Newest first, since the
    /// newest are the ones a status is told from, and so the ones to have
    /// read when a pass runs out of time.
    struct Records: Sequence, IteratorProtocol {
        /// `{"type":"x"}` and a little: no tool has a shorter one.
        nonisolated static let shortest = 16

        private let lines: Data
        /// Where the lines not yet looked at end.
        private var end: Int

        nonisolated init(_ lines: Data) {
            self.lines = lines
            end = lines.count
        }

        nonisolated mutating func next() -> Data? {
            var end = end
            let record = lines.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Range<Int>? in
                while end > 0 {
                    var start = end
                    while start > 0, bytes[start - 1] != UInt8(ascii: "\n") { start -= 1 }
                    let line = start..<end
                    end = Swift.max(start - 1, 0)
                    if line.count >= Self.shortest, bytes[start] == UInt8(ascii: "{") { return line }
                }
                return nil
            }
            self.end = end
            return record.map { lines[(lines.startIndex + $0.lowerBound)..<(lines.startIndex + $0.upperBound)] }
        }
    }

    // MARK: - JSON and names

    /// What a document may hold and still be parsed: so many keys in all,
    /// so many bytes of them together and in any one, nested no deeper than
    /// this. Every document these tools were seen to write holds a few
    /// hundred keys at most, of a few bytes each where it is read here.
    nonisolated static let maxKeys = 2048
    nonisolated static let maxAllKeyBytes = 64 * 1024
    nonisolated static let maxKeyBytes = 2048
    nonisolated static let maxDepth = 128

    /// `data` as JSON, or nil when it is not, or is not safe to parse. What
    /// is left costs some twenty milliseconds a megabyte, and at most forty
    /// besides for its keys.
    ///
    /// Foundation lets go of what it built, twenty times the size of the
    /// text and more, only with the autorelease pool around it, and a task
    /// has none but its own. So whoever parses one document after another
    /// that may be large drains a pool for each.
    nonisolated static func json(_ data: Data) -> Any? {
        guard isSafeToParse(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Whether JSONSerialization can be given a document whose author may
    /// mean harm, found by looking at each byte once.
    ///
    /// - It recurses, and gives up only past 512 levels, which is more than
    ///   the small stack of a task holds: less than three kilobytes of
    ///   nested objects ended the app.
    /// - It keeps an object's keys in a table hashed without a seed. With
    ///   every key made to hash alike, each is compared with all the ones
    ///   before it, over as much as they share: a quarter of a megabyte
    ///   took a second, and sixteen megabytes would take an hour.
    /// - The Swift dictionary made of the result hashes a key as text (see
    ///   `name`).
    /// - It reads UTF-16 as well, which this does not. JSON in UTF-8 never
    ///   holds a NUL, and in UTF-16 always does.
    ///
    /// Nor is it given a document that never closes. It would refuse that,
    /// and takes longer to refuse a line than to read a good one.
    nonisolated static func isSafeToParse(_ json: some ContiguousBytes) -> Bool {
        json.withUnsafeBytes { bytes in
            var keys = 0, keyBytes = 0, depth = 0
            var isInString = false, string = 0..<0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                defer { index += 1 }
                if byte == 0 { return false }
                if isInString {
                    if byte == UInt8(ascii: "\\") {
                        // Whatever it escapes is part of the string.
                        index += 1
                    } else if byte == UInt8(ascii: "\"") {
                        isInString = false
                        string = string.lowerBound..<index
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""):
                    isInString = true
                    string = (index + 1)..<(index + 1)
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    if depth > maxDepth { return false }
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                case UInt8(ascii: ":"):
                    // The string before a colon is a key.
                    keys += 1
                    keyBytes += string.count
                    guard keys <= maxKeys, keyBytes <= maxAllKeyBytes, string.count <= maxKeyBytes
                    else { return false }
                default:
                    break
                }
            }
            return depth == 0 && !isInString
        }
    }

    /// The longest name in any of these files: an id, a type, a status. An
    /// id names a file as well, and no file's name is longer.
    nonisolated static let maxNameBytes = 255
    /// The longest path there is on either system (Linux's; macOS stops at
    /// a quarter of it).
    nonisolated static let maxPathBytes = 4096

    /// `value` when it is text no longer than a name, else nil. For whatever
    /// is going to be compared, or looked up in a table.
    ///
    /// Swift compares and hashes text in normal form, and putting a run of
    /// combining marks in order takes the square of its length. Comparing
    /// half a megabyte of them with one word took five seconds, and a type
    /// is compared with several, each inside a call no clock can interrupt.
    nonisolated static func name(_ value: Any?, maxBytes: Int = maxNameBytes) -> String? {
        guard let text = value as? String, text.utf8.count <= maxBytes else { return nil }
        return text
    }

    /// The same for a path.
    nonisolated static func path(_ value: Any?) -> String? {
        name(value, maxBytes: maxPathBytes)
    }

    /// What a path says about itself without being read. Links are
    /// followed, as the readers follow them.
    struct Facts {
        /// The entry itself, whatever name reached it.
        struct Identity: Hashable {
            let device: dev_t
            let inode: ino_t
        }

        let isDirectory: Bool
        let identity: Identity
        let size: Int
        let modified: Date
    }

    /// Nil when nothing is there, or it cannot be asked.
    nonisolated static func facts(of url: URL) -> Facts? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return Facts(
            isDirectory: info.st_mode & S_IFMT == S_IFDIR,
            identity: Facts.Identity(device: info.st_dev, inode: info.st_ino),
            size: Int(info.st_size),
            modified: Date(timeIntervalSince1970: modified))
    }
}
