import Foundation

/// Whole-file reads with a ceiling. Monitors read agent state from this Mac
/// and from a remote host's mirror alike, and the mirror's files take the
/// logical size the remote host names: a sparse file of tens of gigabytes
/// costs the host nothing to name and would cost a whole-file read all of
/// it. Every whole-file read of agent state goes through here instead.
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

        /// Returns what a read held back and did not use.
        nonisolated func giveBack(_ unused: Int) {
            lock.withLock { left += unused }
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
