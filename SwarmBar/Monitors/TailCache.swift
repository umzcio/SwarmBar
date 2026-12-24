import Foundation

/// Remembers a computed value for a file keyed by its size and
/// modification date. Discovery runs every few seconds over every
/// transcript in the window, and almost none of them change between
/// polls, so re-reading and re-computing them is pure waste.
///
/// Caution for callers: only cache values that do not depend on anything
/// besides the file's bytes. A value derived from the current time (a
/// staleness verdict, for example) would freeze that verdict the moment
/// it is cached, which is a subtler bug than it sounds: the row would
/// stop updating even though nothing is wrong with the cache itself.
///
/// Safe to call from the detached discovery tasks: all access is behind
/// a lock.
final class TailCache<Value>: @unchecked Sendable {
    private struct Entry {
        let size: Int
        let modified: Date
        let value: Value
    }

    /// One entry a path, for the version last computed. The version was
    /// part of the key once, so each store went through every entry to
    /// find the one it replaced. This Mac and every host share a cache, and
    /// a home with four thousand small files that change made a pass take
    /// twelve seconds, for everyone waiting on it.
    private var storage: [String: Entry] = [:]
    private let lock = NSLock()

    /// Returns the cached value for this file version, or computes and
    /// stores it. It takes the place of any other version's, so the cache
    /// does not grow with edits. Nothing is stored when `compute` gives nil
    /// or throws, and the next call tries again.
    func value(
        for file: URL, size: Int, modified: Date, compute: () throws -> Value?
    ) rethrows -> Value? {
        let path = file.path
        lock.lock()
        let kept = storage[path]
        lock.unlock()
        if let kept, kept.size == size, kept.modified == modified { return kept.value }

        guard let fresh = try compute() else { return nil }

        lock.lock()
        storage[path] = Entry(size: size, modified: modified, value: fresh)
        lock.unlock()
        return fresh
    }

    /// The value last kept for `file`, whatever version of it that was.
    /// Only for what no later version changes.
    func last(for file: URL) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage[file.path]?.value
    }

    /// Drops entries for files no longer in the discovery window, but only
    /// beneath the roots the caller scanned. One cache serves this Mac and
    /// every remote host's mirror, and each discovery pass sees only its
    /// own roots; evicting everything it did not see would have each pass
    /// throw away the others' tails, so every poll would read them all
    /// again.
    func retain(paths: Set<String>, under roots: [String]) {
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        lock.lock()
        let gone = storage.keys.filter { path in
            !paths.contains(path) && prefixes.contains { path.hasPrefix($0) }
        }
        for path in gone { storage[path] = nil }
        lock.unlock()
    }
}
