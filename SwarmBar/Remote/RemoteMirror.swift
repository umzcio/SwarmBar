import Foundation
import Synchronization

enum RemoteMirrorError: Error, CustomStringConvertible {
    case cannotCreate(String)
    case outsideMirror(String)
    case nameRefused(String)
    case conflict(String)
    case deleted(String)

    var description: String {
        switch self {
        case .cannotCreate(let path): "cannot create mirror file \(DisplayText.line(path))"
        case .outsideMirror(let path): "refused a path outside the mirror: \(DisplayText.line(path))"
        case .nameRefused(let path): "this Mac's file system refuses the name \(DisplayText.line(path))"
        case .conflict(let path): "another entry stands where \(DisplayText.line(path)) belongs"
        case .deleted(let path): "the mirror at \(path) was deleted while in use"
        }
    }
}

/// A sparse local copy of one host's agent state. Each remote path lives at
/// the same path beneath `root`, and each chunk the helper ships is written
/// at its true offset, so a 10 MB transcript of which only the last 64 KB
/// was shipped is a 10 MB file that is a hole up to its tail. The local
/// monitors' readers seek from the end or read from the start, never
/// through the middle, so they run against this tree unchanged and there is
/// no second parser for remote sessions.
///
/// Nothing here interprets agent state. Bytes land exactly where the helper
/// says they belong; correcting a chunk would break the next growth chunk,
/// which the helper computes against what it believes was shipped.
struct RemoteMirror: Sendable {
    let root: URL
    /// Whether a refused F_PUNCHHOLE has been logged yet. Shared by every
    /// copy of this mirror, so a volume that refuses every punch is
    /// reported once rather than on every write of every poll.
    private let punchFailureLogged = PunchFailureFlag()
    /// What the mirror remembers of the stream filling it, from one
    /// snapshot to the next. Shared by every copy, as the files are.
    private let notes = StreamNotes()

    /// Files the mirror does not hold as the helper believes, by remote
    /// path: the newest bytes it shipped for them were left out here, for
    /// whatever reason. The helper goes on from what it sent, so all that
    /// follows for such a file, an "unchanged" listing or only what was
    /// appended since, says nothing about the copy here, and is left out
    /// too until the file ships whole again (`reset`). RemoteStateVouch
    /// reads each as omitted, so a row whose request is told from one, a
    /// Codex, Grok or Antigravity row, takes no keys.
    ///
    /// Only what the newest snapshot listed. The helper forgets a file it
    /// looked for and did not find, and ships it whole when it comes back.
    /// With one it did not get to it goes on from what it sent before, and
    /// the first record says from what (RemoteFileRecord.since). The copy
    /// here is looked at then. Nothing is remembered of such files, since a
    /// home's owner can have any number of them left out, for good.
    var behind: Set<String> { notes.current.behind }

    /// A file whose mirror occupies more than this is trimmed. Growth chunks
    /// append for as long as a session runs, and without a bound one long
    /// session would grow its mirror to the size of the real transcript,
    /// which is the copy this design exists to avoid.
    static let trimThresholdBytes = 8 * 1024 * 1024
    /// What trimming keeps from the end: the widest tail any local reader
    /// takes, so every reader sees the same lines after a trim as before.
    static let trimKeepBytes = ClaudeCodeMonitor.maxTailBytes
    /// The largest logical size a mirror file may take. A sparse file of
    /// any size costs the remote host nothing to name, so a record whose
    /// size or chunk end passes this is treated as an omission and never
    /// written. Far past any honest transcript, which the mirror holds
    /// sparse anyway.
    static let maxFileBytes = 4 * 1024 * 1024 * 1024
    /// The most one record's chunks may carry, summed: the helper's own
    /// ceiling on a whole file (WHOLE_MAX_BYTES), which is also more than a
    /// head and a 4 MB tail together. A record carrying more is from no
    /// helper SwarmBar ships, and is an omission like an oversized one.
    static let maxRecordBytes = 16 * 1024 * 1024
    /// The most components a mirror path may have beneath `root`. Every
    /// honest path is a dozen or so deep. Without a bound each path costs
    /// work per component (the links cleared on the way to it, the sweep's
    /// ancestors), and PATH_MAX alone still allows five hundred.
    static let maxDepth = 64
    /// The longest remote path `local` will look at. Canonical
    /// decomposition shrinks UTF-8 by at most a factor of three (U+1FEF is
    /// three bytes and decomposes to a one-byte grave accent), so nothing
    /// longer could pass `holds`, and refusing it before splitting keeps
    /// one path's cost bounded however long the host makes it.
    static let maxRemotePathBytes = 4 * Int(PATH_MAX)

    let budget: Budget
    /// Off only in tests, to stand in for a volume that refuses
    /// F_PUNCHHOLE.
    let punchesHoles: Bool

    init(root: URL, budget: Budget = .standard, punchesHoles: Bool = true) {
        self.root = root.standardizedFileURL
        self.budget = budget
        self.punchesHoles = punchesHoles
    }

    /// Where a host's mirror lives. Only computed here, never created: the
    /// directory appears on the first `apply`, so a user with no hosts
    /// configured never gets one.
    static func root(forHost id: UUID) -> URL {
        hostsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The directory every host's mirror lives under. Discarded whole at
    /// launch: a mirror only means anything to the helper stream that
    /// filled it, and that stream ended with the previous run.
    static var hostsRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appendingPathComponent("app.swarmbar.SwarmBar", isDirectory: true)
            .appendingPathComponent("remote", isDirectory: true)
    }

    /// Discards every mirror at launch without holding up the menu bar
    /// item. A multi-host mirror can be thousands of files, so the
    /// directory is only renamed aside here, which is one call whatever it
    /// holds, and the renamed copy is deleted off the main thread, along
    /// with any an earlier launch moved aside and never finished. A rename
    /// of a directory that is not there fails and creates nothing, so a
    /// user with no hosts still never gets one. Returns the deletion, for
    /// tests to wait on.
    @discardableResult
    nonisolated static func discard(_ root: URL = hostsRoot) -> Task<Void, Never>? {
        let manager = FileManager.default
        let parent = root.deletingLastPathComponent()
        let prefix = root.lastPathComponent + ".discarded-"
        let aside = parent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let moved = (try? manager.moveItem(at: root, to: aside)) != nil
        let leftovers = ((try? names(in: parent.path)) ?? []).filter { $0.hasPrefix(prefix) }
        guard moved || !leftovers.isEmpty else { return nil }
        return Task.detached(priority: .utility) {
            for name in leftovers {
                try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
            }
        }
    }

    /// The mirror path for a remote absolute path, or nil for anything that
    /// could land outside `root`. The paths come from a remote host and are
    /// not trusted: a `..` component would let `/root/../../etc/x` climb
    /// out of the mirror and into the Mac's own files.
    ///
    /// Everything here works on bytes. A Swift String splits and compares by
    /// grapheme cluster, and a combining mark after a slash (or a Prepend
    /// character before one) fuses with it, so a grapheme split reads
    /// `A\u{0600}/..` as one harmless component while the kernel, which
    /// splits on the byte, reads `A\u{0600}` and then `..`.
    func local(_ remotePath: String) -> URL? {
        guard remotePath.utf8.count <= Self.maxRemotePathBytes else { return nil }
        let bytes = Array(remotePath.utf8)
        guard bytes.first == Self.slash, !bytes.contains(0) else { return nil }
        let components = bytes.split(separator: Self.slash)
        guard !components.contains(where: Self.isDotComponent) else { return nil }
        guard !components.isEmpty else { return root }
        // Split on an ASCII byte, so every piece is still whole UTF-8.
        let relative = String(decoding: Array(components.joined(separator: [Self.slash])), as: UTF8.self)
        let url = URL(fileURLWithPath: root.path + "/" + relative)
        return contains(url) ? url : nil
    }

    /// `local(remotePath)` when it can be state of the home mirrored at
    /// `home`, and nil anywhere else: beneath a dot directory at the home's
    /// top, where every tool keeps its state and no home that is read apart
    /// from this one can be (sharedHomes).
    func local(_ remotePath: String, stateOf home: URL) -> URL? {
        guard let url = local(remotePath),
              Self.beneath(Array(url.path.utf8), Array(home.path.utf8))?.first == UInt8(ascii: ".")
        else { return nil }
        return url
    }

    /// True when `url` lies strictly beneath `root`, checked on both byte
    /// forms the kernel is handed: the path string, which lstat and friends
    /// take as is, and the file system representation, which FileManager and
    /// FileHandle take. Foundation decomposes accented characters in both,
    /// and canonical decomposition never yields a slash or a dot, but the
    /// proof is made on the bytes rather than on that argument.
    func contains(_ url: URL) -> Bool {
        guard Self.isBeneath(Array(url.path.utf8), Array(root.path.utf8)) else { return false }
        let pathRepresentation = url.withUnsafeFileSystemRepresentation(Self.bytes)
        let rootRepresentation = root.withUnsafeFileSystemRepresentation(Self.bytes)
        guard let pathRepresentation, let rootRepresentation else { return false }
        return Self.isBeneath(pathRepresentation, rootRepresentation)
    }

    /// Whether this Mac's file system can hold an entry at `url`, which
    /// already maps inside the mirror. The remote host names every path, and
    /// a name Linux allows can be one APFS refuses once Foundation spells it
    /// decomposed: APFS takes 255 characters a name, counted in that
    /// spelling (measured: 255 ASCII or 85 of U+0390, three apiece, land,
    /// and one more fails), and the kernel 1024 bytes a path. Counted in
    /// UTF-16 units, which are never fewer than the characters. Nor may it
    /// lie more than `maxDepth` components beneath the root.
    ///
    /// Nor may one of those open with U+FEFF. APFS takes the name, and
    /// Foundation then drops the mark where it lists a directory or reads
    /// the end of a path, so the entry goes by a name that is not its own:
    /// see `names`. No agent names anything so.
    func holds(_ url: URL) -> Bool {
        guard let representation = url.withUnsafeFileSystemRepresentation(Self.bytes),
              representation.count < Int(PATH_MAX),
              let rootRepresentation = root.withUnsafeFileSystemRepresentation(Self.bytes)
        else { return false }
        let names = representation.split(separator: Self.slash)
        let above = rootRepresentation.split(separator: Self.slash).count
        guard names.count - above <= Self.maxDepth,
              !names.dropFirst(above).contains(where: { $0.starts(with: Self.byteOrderMark) })
        else { return false }
        return !names.contains { name in
            String(decoding: name, as: UTF8.self).utf16.count > Int(NAME_MAX)
        }
    }

    private static let byteOrderMark = Array("\u{FEFF}".utf8)

    /// The remote paths of file records that this Mac could not keep apart
    /// from another record of `snapshot`. APFS folds case and canonical
    /// spelling by default, so `/h/A` and `/h/a` are one entry here while
    /// the host holds two, and a file standing where another record needs
    /// a directory (the same path string, or one differing only that way)
    /// can never be written beside it. Writing it anyway would delete that
    /// directory with whatever another record put in it, or fail the
    /// snapshot, which one account's file names must never do to a host.
    ///
    /// A file collides when another record of any kind (file, directory,
    /// omission or home) has the same folded path, or lies beneath it.
    /// Both of two clashing files collide, since neither can be told to be
    /// the one the host meant. Folded always, even on a volume that does
    /// not fold, which costs only a home's own pairs of names that differ
    /// in case alone. Apply treats these files as omissions, and so does
    /// RemoteStateVouch.
    ///
    /// Nothing is written for a path this Mac cannot hold, so that one is in
    /// nobody's way. A home called as another is but for a U+FEFF in front
    /// folds onto it, and is one such: counted here, its owner could take any
    /// file out of the other home by having one of the same name.
    func collidingFiles(in snapshot: RemoteSnapshot) -> Set<String> {
        func key(_ path: String) -> [UInt8]? {
            local(path).flatMap { holds($0) ? Self.foldedKey($0.path) : nil }
        }
        let files = snapshot.files.compactMap { record in key(record.path).map { (record.path, $0) } }
        let others = (snapshot.dirs.map(\.path) + snapshot.omitted.map(\.path) + snapshot.homes.map(\.path))
            .compactMap(key)
        let all = Kept(keys: files.map(\.1) + others)
        return Set(files.filter { all.count($0.1) > 1 || all.hasBeneath($0.1) }.map(\.0))
    }

    static let collisionReason = "another record names the same entry on this Mac's file system"
    /// How many of a home's skipped records one snapshot's warnings name.
    static let maxNamedSkips = 16

    /// One key for every spelling this Mac's file system may hold as one
    /// entry: case folded and canonically decomposed, as APFS compares
    /// names, in UTF-8. Foundation's folding leaves alone a few letters that
    /// APFS folds (U+1C80 to U+1C88, old forms of Cyrillic letters), so any
    /// that still folds goes by its capital. Characters that never show are
    /// dropped, as HFS+ drops them when it compares.
    static func foldedKey(_ path: String) -> [UInt8] {
        // Nearly every path, and each is asked about on every poll.
        if path.utf8.allSatisfy({ $0 < 0x80 }) {
            return path.utf8.map { UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0 ? $0 | 0x20 : $0 }
        }
        var folded = String.UnicodeScalarView()
        for scalar in path.folding(options: [.caseInsensitive], locale: nil).unicodeScalars {
            if scalar.isASCII {
                folded.append(scalar)
            } else if scalar.properties.changesWhenCaseFolded {
                folded.append(contentsOf: scalar.properties.uppercaseMapping.lowercased().unicodeScalars)
            } else if !scalar.properties.isDefaultIgnorableCodePoint {
                folded.append(scalar)
            }
        }
        return Array(String(folded).decomposedStringWithCanonicalMapping.utf8)
    }

    /// The homes of `snapshot`, by path, that are not a directory of their
    /// own in this mirror. It keeps each home at the home's own path, and a
    /// Mac folds case and canonical spelling, so /home/Ann and /home/ann,
    /// two accounts on the host, are one directory here, and /home/Ann/b
    /// lies in the home of ann. Read, each would show the other's sessions
    /// as its own, a planted one beside a real process id included; swept,
    /// each would lose its files to the other's spelling on every poll. So
    /// such a home is not written, swept (apply) or read
    /// (RemoteDiscovery.discover, `home`), whichever account came first.
    /// One account's home under two names is not among them: the helper
    /// lists it once (home_dirs in swarmbar-helper.py).
    ///
    /// One home inside another on the host too stays apart here as it does
    /// there. Everything a monitor reads in a home is beneath a dot
    /// directory at its top (.claude, .codex and so on), so the outer home's
    /// rows never come from the inner one, whose records are its own. Only
    /// an inner home beneath one of those would be read as part of the
    /// outer, and then neither is. A home inside one that is not read is in
    /// a directory nothing sweeps, so it is not read either.
    ///
    /// Folded always, as for files.
    func sharedHomes(in snapshot: RemoteSnapshot) -> Set<String> {
        let base = Self.foldedKey(root.path)
        // A home that maps to the root, or that this Mac cannot hold, has
        // no directory here to share.
        func key(_ home: RemoteHome) -> [UInt8]? {
            local(home.path).flatMap { $0.path != root.path && holds($0) ? Self.foldedKey($0.path) : nil }
        }
        /// The keys of the directories above a home's, nearest first.
        func above(_ key: [UInt8]) -> [[UInt8]] {
            key.indices.reversed().filter { $0 > base.count && key[$0] == Self.slash }.map { Array(key[..<$0]) }
        }
        let keys = snapshot.homes.map(key)
        var places: [[UInt8]: RemoteHome] = [:]
        var shared = Set<[UInt8]>()
        for (home, key) in zip(snapshot.homes, keys) {
            guard let key else { continue }
            if let other = places.updateValue(home, forKey: key),
               !other.path.utf8.elementsEqual(home.path.utf8) || other.user != home.user {
                shared.insert(key)
            }
        }
        for (key, inner) in places {
            for outer in above(key) {
                guard let home = places[outer] else { continue }
                let rest = Self.beneath(Self.exact(inner.path), Self.exact(home.path))
                if rest == nil || rest?.first == UInt8(ascii: ".") { shared.formUnion([key, outer]) }
            }
        }
        for key in places.keys where above(key).contains(where: shared.contains) { shared.insert(key) }
        return Set(zip(snapshot.homes, keys).filter { $1.map(shared.contains) == true }.map(\.0.path))
    }

    /// Where a home's own state is in the mirror, or nil for one that has
    /// none to read: a path that does not map, a home the newest snapshot
    /// listed beside another it shares a directory with here, or one that
    /// this Mac cannot hold. Nothing is written for that one, and what its
    /// name finds may be another's: a disk that takes no notice of a U+FEFF
    /// opens the home called the same without it.
    func home(_ remotePath: String) -> URL? {
        guard !notes.current.sharedHomes.contains(remotePath), let url = local(remotePath), holds(url) else { return nil }
        return url
    }

    /// How many of a head's lines are looked at for its first timestamp, as
    /// many as the helper looks at (HEAD_LINES_MAX in swarmbar-helper.py).
    /// It is on one of the first few records of any real transcript.
    static let maxHeadLines = 256

    /// Whether `error` is an entry of the wrong kind standing where a record
    /// belongs, past what `collidingFiles` foresees: that record's problem.
    static func isConflict(_ error: Error) -> Bool {
        if case RemoteMirrorError.conflict = error { return true }
        return false
    }

    /// Whether `error` is the file system refusing a name, which is that
    /// one record's problem, rather than the mirror being unusable.
    static func isNameRefusal(_ error: Error) -> Bool {
        if case RemoteMirrorError.nameRefused = error { return true }
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteInvalidFileName.rawValue {
            return true
        }
        let posix = error.domain == NSPOSIXErrorDomain ? error : error.userInfo[NSUnderlyingErrorKey] as? NSError
        guard let posix, posix.domain == NSPOSIXErrorDomain else { return false }
        return posix.code == Int(ENAMETOOLONG) || posix.code == Int(EILSEQ)
    }

    private static let slash = UInt8(ascii: "/")

    /// A remote path's own bytes, with one slash between names. Two paths
    /// are one on the host only when these are equal, while a String, and
    /// the path `local` gives, take two spellings of an accent for one.
    private static func exact(_ remotePath: String) -> [UInt8] {
        remotePath.utf8.split(separator: slash).flatMap { [slash] + $0 }
    }

    private static func isDotComponent(_ component: ArraySlice<UInt8>) -> Bool {
        component.elementsEqual([UInt8(ascii: ".")]) || component.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")])
    }

    private static func bytes(_ pointer: UnsafePointer<CChar>?) -> [UInt8]? {
        guard let pointer else { return nil }
        return Array(UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self),
                                         count: strlen(pointer)))
    }

    /// The bytes of `path` after `base` and the slash that follows it, or
    /// nil when `path` is not strictly beneath `base` or any byte-level
    /// component of the rest is `.` or `..`.
    private static func beneath(_ path: [UInt8], _ base: [UInt8]) -> ArraySlice<UInt8>? {
        guard path.count > base.count + 1, path.starts(with: base), path[base.count] == slash else { return nil }
        let rest = path[(base.count + 1)...]
        guard !rest.contains(0),
              !rest.split(separator: slash).contains(where: isDotComponent)
        else { return nil }
        return rest
    }

    private static func isBeneath(_ path: [UInt8], _ base: [UInt8]) -> Bool {
        beneath(path, base) != nil
    }

    /// The remote path a mirror file stands for, or nil when `local` is not
    /// inside `root`.
    func remote(_ local: URL) -> String? {
        if let path = Self.relative(local.standardizedFileURL.path, to: root.path) {
            return path
        }
        // A reader that resolved symlinks (/var against /private/var) still
        // names a file inside the mirror.
        return Self.relative(
            local.standardizedFileURL.resolvingSymlinksInPath().path,
            to: root.resolvingSymlinksInPath().path)
    }

    private static func relative(_ path: String, to base: String) -> String? {
        let pathBytes = Array(path.utf8), baseBytes = Array(base.utf8)
        if pathBytes == baseBytes { return "/" }
        guard let rest = beneath(pathBytes, baseBytes) else { return nil }
        return "/" + String(decoding: rest, as: UTF8.self)
    }

    /// Discards the whole mirror. The next snapshot from a fresh helper
    /// stream ships every file anew.
    func reset() throws {
        try notes.turn.withLock {
            notes.current = StreamNotes.Notes()
            var info = stat()
            guard lstat(root.path, &info) == 0 else { return }
            try FileManager.default.removeItem(at: root)
        }
    }

    /// What `read` makes of the mirror while no snapshot is being written to
    /// it, told what the newest one read on the host.
    ///
    /// An answer that is aimed by files here, outside a poll, reads them
    /// through this. A snapshot is written one file after another, and an
    /// answer can rest on two: read as they landed, a Grok session's new
    /// events stood beside its older calls, and the press went to a command
    /// the row never showed. In here every file is as one snapshot left it,
    /// and the index says which of them that snapshot read and which are
    /// only kept (RemoteStateVouch). It holds nothing before the first
    /// snapshot, nor after one that failed part way.
    ///
    /// Waits for as long as a snapshot takes to write, so never call it on
    /// the main actor. And a poll waits for what is read here, so it is
    /// handed the index as worked out when the snapshot landed: that goes
    /// through every file of every home, and an answer needs those of one.
    func betweenSnapshots<T>(_ read: (RemoteStateVouch.Index) -> T) -> T {
        notes.turn.withLock {
            read(notes.current.read ?? RemoteStateVouch.Index(listed: [], omitted: []))
        }
    }

    /// What `snapshot` read (RemoteStateVouch.index), not worked out again
    /// for the one written here last.
    func index(of snapshot: RemoteSnapshot) -> RemoteStateVouch.Index {
        let notes = notes.current
        if let read = notes.read, notes.whole?.id == snapshot.id { return read }
        return RemoteStateVouch.index(snapshot, mirror: self)
    }

    /// What the stream has not shown yet of each home that `snapshot`, the
    /// one written here last, lists: the paths it left out that nothing here
    /// stands in for. None for any other snapshot.
    func unseen(by snapshot: RemoteSnapshot) -> [String: [String]] {
        let notes = notes.current
        return notes.whole?.id == snapshot.id ? notes.unseen.filter { !$0.value.isEmpty } : [:]
    }

    /// The processes the newest snapshot listed for the user of `home`, for
    /// what is read in `betweenSnapshots`: they go with the files there. Nil
    /// for a home it did not list, and when it could not list them.
    func processes(ofHome home: String) -> RemoteProcessFacts? {
        guard let snapshot = notes.current.whole, !snapshot.processesFailed,
              let user = snapshot.homes.first(where: { $0.path.utf8.elementsEqual(home.utf8) })?.user,
              snapshot.processesOver?.contains(where: { $0.utf8.elementsEqual(user.utf8) }) != true
        else { return nil }
        return RemoteProcessFacts(
            processes: snapshot.processes.filter { $0.isRun(by: user) }, failed: false, mirror: self)
    }

    /// Writes one snapshot into the mirror. Throwing leaves the mirror in an
    /// unknown state relative to what the helper believes it shipped, so the
    /// caller must reset it and start a fresh helper stream rather than
    /// carry on.
    ///
    /// Throws only for what no one home can cause: a full disk, a root that
    /// cannot be written, a mirror deleted under it. Every home on the host
    /// comes through the one snapshot, so whatever is wrong with a home's
    /// own records, or their cost, leaves out those and nothing else.
    /// Returns warnings for what was left out, so the caller can surface
    /// them beside the helper's own.
    @discardableResult
    func apply(_ snapshot: RemoteSnapshot) throws -> [String] {
        try notes.turn.withLock { try write(snapshot) }
    }

    private func write(_ snapshot: RemoteSnapshot) throws -> [String] {
        let fm = FileManager.default
        let earlier = notes.current
        // Until this one is written whole, what is here is no snapshot's.
        notes.current.whole = nil
        notes.current.read = nil
        // Every home's files went at once, which is this Mac's doing (a
        // cleaner emptied Caches) and no home's. What follows on the stream
        // cannot bring them back, so it has to start over.
        var rootInfo = stat()
        if earlier.begun, lstat(root.path, &rootInfo) != 0 {
            throw RemoteMirrorError.deleted(root.path)
        }
        // 700 because the mirror holds other users' transcripts when the
        // helper runs as root, and Caches is otherwise readable by anything
        // running as this user with a looser umask.
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

        // A path that does not map is skipped outright: not written, not
        // kept, and not counted toward anything. Nor is one that maps to the
        // root itself, which a record must never replace.
        func mapped(_ path: String) -> URL? {
            guard let url = local(path), url.path != root.path else { return nil }
            return url
        }
        var warnings: [String] = []
        // Paths whose copy here, if there is one, stays as it is.
        var untouched: [String] = []
        // Every record must lie in one of the homes this snapshot lists.
        // The helper only ever ships from those, and the sweep below keeps
        // only what this snapshot accounts for, so a path anywhere else
        // would be written once and then outlive every later snapshot. A
        // home is held to the same bounds as a record, since everything
        // below keeps its path and its ancestors.
        //
        // A home that shares its directory with another is left exactly as
        // it is, like an omission. RemoteDiscovery, which does not read it,
        // is what says so.
        let shared = sharedHomes(in: snapshot)
        // Every record skipped is said to be, the first few of a home by
        // name. An account can have thousands skipped, each named anew every
        // poll, so the rest of its are counted.
        var skipped: [Int?: Int] = [:]
        func skip(_ path: String, _ reason: String, of home: Int?) {
            skipped[home, default: 0] += 1
            guard skipped[home, default: 0] <= Self.maxNamedSkips else { return }
            warnings.append("skipped \(DisplayText.line(path)): \(reason)")
        }
        var homes: [(path: String, url: URL, isShared: Bool)] = []
        var homeAt: [[UInt8]: Int] = [:]
        for home in snapshot.homes {
            guard let url = mapped(home.path) else { continue }
            guard holds(url) else {
                skip(home.path, Self.unheldReason, of: nil)
                continue
            }
            homeAt[Self.exact(home.path)] = homes.count
            homes.append((home.path, url, shared.contains(home.path)))
        }
        // The home a remote path lies in, as an index into `homes`: the
        // innermost one, when one lies in another. By the host's own bytes,
        // since what this Mac makes of a path can be another home's. Only
        // where a home's path could end is anything looked up, so a path
        // of any depth costs little more than reading it.
        let homeLengths = Set(homeAt.keys.map(\.count))
        func home(of remotePath: String) -> Int? {
            let bytes = Self.exact(remotePath)
            for end in stride(from: bytes.count, through: 1, by: -1)
            where (end == bytes.count || bytes[end] == Self.slash) && homeLengths.contains(end) {
                if let home = homeAt[Array(bytes[..<end])] { return home }
            }
            return nil
        }
        // A name this Mac cannot hold is that record's omission alone. The
        // name is its home's owner's to choose, and failing the snapshot
        // would let one account blind every home on the host.
        func held(_ path: String, _ url: URL, of home: Int) -> Bool {
            if holds(url) { return true }
            skip(path, Self.unheldReason, of: home)
            untouched.append(url.path)
            return false
        }
        // What is not here as the helper thinks, before any of this is
        // written: what was left out of the last snapshot, and what a record
        // goes on from after a gap when the copy here is not that.
        var missing = earlier.behind
        for record in snapshot.files where record.since != nil && !record.reset {
            if let url = mapped(record.path), !standsAsSent(record, at: url) { missing.insert(record.path) }
        }
        // A file whose record is left out is behind from here on when the
        // record carried bytes, since the helper now counts them as here. A
        // record that carries none leaves the copy as good as it was.
        var behind = Set<String>()
        func leaveOut(_ record: RemoteFileRecord) {
            if record.reset || !record.chunks.isEmpty || missing.contains(record.path) {
                behind.insert(record.path)
            }
        }
        // How many of each home's records are left out until the host ships
        // them whole, and how many because it is over its share. Either can
        // be all of them, so they are counted rather than named.
        var waiting: [Int: Int] = [:], over: [Int: Int] = [:]
        let colliding = collidingFiles(in: snapshot)
        var files: [(record: RemoteFileRecord, url: URL, home: Int)] = []
        for record in snapshot.files {
            guard let url = mapped(record.path) else { continue }
            guard let home = home(of: record.path) else {
                // What the mirror held for it is swept with its home, so it
                // is behind whether or not the record carried anything.
                skip(record.path, "not in any home the snapshot lists", of: nil)
                behind.insert(record.path)
                continue
            }
            guard !homes[home].isShared, held(record.path, url, of: home) else {
                leaveOut(record)
                continue
            }
            if colliding.contains(record.path) {
                // An omission too: whatever stands at this path stays.
                skip(record.path, Self.collisionReason, of: home)
                untouched.append(url.path)
                leaveOut(record)
                continue
            }
            if let reason = Self.oversizeReason(record) {
                // An omission: the mirror keeps whatever it held for this
                // path, and no file of the named size is ever made.
                skip(record.path, reason, of: home)
                untouched.append(url.path)
                leaveOut(record)
                continue
            }
            if !record.reset, missing.contains(record.path) {
                untouched.append(url.path)
                leaveOut(record)
                waiting[home, default: 0] += 1
                continue
            }
            files.append((record, url, home))
        }
        var dirs = snapshot.dirs.compactMap { record -> (record: RemoteDirRecord, url: URL, home: Int)? in
            guard let url = mapped(record.path), let home = home(of: record.path), !homes[home].isShared,
                  held(record.path, url, of: home)
            else { return nil }
            return (record, url, home)
        }
        // An omission this Mac could never hold keeps nothing, since
        // nothing can be at its path; it is refused like a record.
        var leftOut: [Int: [(path: String, url: URL)]] = [:]
        let omissions = snapshot.omitted.compactMap { omission -> URL? in
            guard let url = mapped(omission.path), let home = home(of: omission.path) else { return nil }
            guard holds(url) else {
                skip(omission.path, Self.unheldReason, of: home)
                return nil
            }
            leftOut[home, default: []].append((omission.path, url))
            return url
        }
        let omitted = Set((omissions.map(\.path) + untouched + homes.filter(\.isShared).map(\.url.path))
            .map(Self.foldedKey))
        let fileKeys = Set(files.map { Self.foldedKey($0.url.path) })
        let homeKeys = homes.map { Self.foldedKey($0.url.path) }
        let keep = Kept(keys: Array(fileKeys) + dirs.map { Self.foldedKey($0.url.path) } + omitted + homeKeys)

        // A home that is gone goes first, where one listed now folds onto
        // its name. The sweep would take its files for that home's, and
        // they are another account's state.
        let listed = Set(homes.map { Array($0.path.utf8) })
        var writers: [[UInt8]: StreamNotes.Writer] = [:]
        // Files taken out here that a record may still count on, by key.
        var takenOut = Set<[UInt8]>()
        for (home, key) in zip(homes, homeKeys) {
            if let writer = earlier.writers[key] {
                if listed.contains(writer.home) {
                    writers[key] = writer
                } else if try clearLinks(to: writer.place, including: true), lstat(writer.place, &rootInfo) == 0 {
                    walk(from: writer.place) { path, _, _ in takenOut.insert(Self.foldedKey(path)) }
                    try fm.removeItem(atPath: writer.place)
                }
            }
            if !home.isShared {
                writers[key] = StreamNotes.Writer(home: Array(home.path.utf8), place: home.url.path)
            }
        }

        // Sweep first, from the root, so whatever this snapshot does not
        // account for goes wherever it sits, a home no longer listed
        // included. It also removes every symlink, so the writes below
        // never pass through one. A home the helper could not list is
        // omitted, which keeps it whole: "could not look" is not "nothing
        // there".
        try sweep(keep: keep, omitted: omitted, files: fileKeys)

        // A file taken out is behind like one never taken, whatever its
        // record says and whether or not its home is read this time.
        func noteTakenOut(_ keys: Set<[UInt8]>) {
            guard !keys.isEmpty else { return }
            for record in snapshot.files where !record.reset {
                if let url = mapped(record.path), keys.contains(Self.foldedKey(url.path)) { behind.insert(record.path) }
            }
            files.removeAll { !$0.record.reset && behind.contains($0.record.path) }
        }
        noteTakenOut(takenOut)

        // A growth chunk starts where the helper believes the copy here
        // ends. Where it does not (the file is gone, or holds something
        // older), writing it would leave a gap that reads as part of the
        // file, so it is left out like a ship that never landed.
        files.removeAll { record, url, home in
            guard !record.reset, let start = record.chunks.map(\.offset).min() else { return false }
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) == start {
                return false
            }
            leaveOut(record)
            waiting[home, default: 0] += 1
            return true
        }

        // What each home may have is settled on what is left after the
        // sweep, and before anything is written, so the mirror never passes
        // its budget and no home pays for another's records: a home over its
        // share, or among the largest when all of them would pass the total,
        // has its own left out, and everything else is written. First with
        // each held to its share alone, which is all an honest host needs.
        let places = Dictionary(zip(homeKeys, homes.indices), uniquingKeysWith: { $1 })
        var holding = holdings(homes: places)
        func planned() -> [Write] {
            dirs.map { Write(home: $0.home, directory: $0.url.path, cost: Amount()) }
                + files.map { Write(home: $0.home, directory: Self.parent($0.url.path), cost: cost(of: $0.record, at: $0.url)) }
        }
        var writes = planned()
        var plan = admit(writes, holding: holding, limits: [:])
        let limits = budget.cuts(plan.using)
        if !limits.isEmpty {
            // What a home has already can be over what is left for it, and
            // then its oldest files go.
            let evicted = evict(homes: places, holding: &holding, to: limits) { over[$0, default: 0] += 1 }
            noteTakenOut(evicted)
            writes = planned()
            plan = admit(writes, holding: holding, limits: limits)
        }
        for index in plan.refused {
            over[writes[index].home, default: 0] += 1
            if index >= dirs.count { leaveOut(files[index - dirs.count].record) }
        }
        files = files.indices.filter { !plan.refused.contains(dirs.count + $0) }.map { files[$0] }
        dirs = dirs.indices.filter { !plan.refused.contains($0) }.map { dirs[$0] }

        // A name the file system still refuses, past what holds() can
        // foresee, is skipped the same way, and so is an entry of the wrong
        // kind past what collidingFiles foresees. Anything else, a full
        // disk or an unwritable root, means the mirror itself is unusable.
        var refused = Set<String>()
        for (record, url, home) in dirs {
            do {
                try createDirectory(url)
            } catch where Self.isNameRefusal(error) {
                skip(record.path, Self.unheldReason, of: home)
                refused.insert(url.path)
            } catch where Self.isConflict(error) {
                skip(record.path, Self.collisionReason, of: home)
                refused.insert(url.path)
            }
        }
        // What the writes have really added, file by file. The estimate
        // takes every gap for punched, until a volume first refuses to punch
        // one, and then that gap stays allocated. So a home is written no
        // further once its real figure passes what it may have, rather than
        // once the disk is full, and the file that took it there goes again.
        var full = Set<Int>()
        func allocated(_ url: URL) -> Int {
            var info = stat()
            return lstat(url.path, &info) == 0 ? Int(info.st_blocks) * 512 : 0
        }
        for (record, url, home) in files {
            if full.contains(home), !record.chunks.isEmpty {
                over[home, default: 0] += 1
                leaveOut(record)
                continue
            }
            let before = allocated(url)
            do {
                for reason in try write(record, to: url) {
                    skip(record.path, reason, of: home)
                    leaveOut(record)
                }
            } catch where Self.isNameRefusal(error) {
                skip(record.path, Self.unheldReason, of: home)
                leaveOut(record)
            } catch where Self.isConflict(error) {
                skip(record.path, Self.collisionReason, of: home)
                leaveOut(record)
            }
            let after = allocated(url), used = (holding[home] ?? Amount()).bytes + after - before
            holding[home, default: Amount()].bytes = used
            if after > before, used > (limits[home] ?? budget.home).bytes, unlink(url.path) == 0 {
                holding[home, default: Amount()].bytes -= after
                full.insert(home)
                over[home, default: 0] += 1
                leaveOut(record)
            }
        }
        // Last, because creating and removing entries above moves a
        // directory's mtime. Only on what is still a directory, since a
        // file whose name folds onto one may have taken its place.
        for (record, url, _) in dirs where !refused.contains(url.path) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let attributes = Self.times(
                modified: PlausibleDate.epoch(record.mtime),
                created: record.created.flatMap { PlausibleDate.epoch($0) })
            if !attributes.isEmpty {
                try fm.setAttributes(attributes, ofItemAtPath: url.path)
            }
        }
        func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
        for (index, home) in homes.enumerated()
        where waiting[index] != nil || over[index] != nil || skipped[index] != nil {
            let name = DisplayText.line(home.path)
            if let count = waiting[index] {
                warnings.append("left \(counted(count, "file")) in \(name) as before, until the host ships them whole")
            }
            if let count = over[index] {
                warnings.append("left out \(counted(count, "record")) of \(name), over its share of this Mac's mirror")
            }
            if let count = skipped[index], count > Self.maxNamedSkips {
                warnings.append("skipped \(counted(count - Self.maxNamedSkips, "more record")) of \(name)")
            }
        }
        if let count = skipped[nil], count > Self.maxNamedSkips {
            warnings.append("skipped \(counted(count - Self.maxNamedSkips, "more record")) of no home listed")
        }
        // What it listed, for betweenSnapshots, and not the bytes it
        // carried, which are here. Any record refused for those is behind.
        var listing = snapshot
        listing.files = snapshot.files.map(\.asListed)
        notes.current = StreamNotes.Notes(
            begun: true, whole: listing, behind: behind, sharedHomes: shared, writers: writers)
        // From the notes just made, which say what is behind.
        notes.current.read = RemoteStateVouch.index(listing, mirror: self)
        // What this Mac left out is as good as left out by the helper.
        for path in behind {
            if let url = mapped(path), let home = home(of: path) { leftOut[home, default: []].append((path, url)) }
        }
        var unseen: [String: [String]] = [:]
        for (index, home) in homes.enumerated() where !home.isShared {
            unseen[home.path] = self.unseen(leftOut[index] ?? [], of: home.path, before: earlier.unseen[home.path])
        }
        notes.current.unseen = unseen
        return warnings
    }

    /// Whether the file at `url` is what a record with `since` goes on from:
    /// of that length, and with the time a file here is given, which nothing
    /// changes afterwards. A Date keeps it to well under a microsecond. Where
    /// the host's time is one no file here is given (PlausibleDate), it
    /// cannot be told, and the file is waited for until it ships whole.
    private func standsAsSent(_ record: RemoteFileRecord, at url: URL) -> Bool {
        var info = stat()
        guard let since = record.since, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              Int(info.st_size) == record.chunks.map(\.offset).min() ?? record.size
        else { return false }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        return abs(modified - since) < 0.001
    }

    /// Which of the paths `leftOut` of a home stand for something that no
    /// snapshot of this stream has shown.
    ///
    /// Later on a stream, what is left out keeps the copy that is here, and
    /// its rows are read from that. But every stream starts with an empty
    /// mirror, and there a file left out is one that is nowhere, which reads
    /// just like one that is gone from the host. So does a file that this Mac
    /// left out or let go.
    ///
    /// Whether all of a directory is here cannot be seen by looking at it: a
    /// helper that ran out of time has shipped some of it. That takes a
    /// snapshot that left out nothing in it, once. `before` is what this
    /// gave the last time, nil when the stream had not listed the home. It is
    /// told for each tool's part of the home (RemoteUnseen.part), so a home
    /// that never gets through all of its tools at once is still known to
    /// have shown each.
    ///
    /// Those parts are few, whatever the host calls its folders, and are told
    /// of once, however often it says that it left out the home. As many as
    /// it named the last time, for each time it says so now, came to
    /// gigabytes for two short replies.
    private func unseen(
        _ leftOut: [(path: String, url: URL)], of home: String, before: [String]?
    ) -> [String] {
        let above = Self.exact(home).count + 1
        func part(_ path: String) -> String? { RemoteUnseen.part(at: Self.exact(path).dropFirst(above)) }
        // The parts not shown yet, or nil while the home itself has not been.
        let parts = before.map { Set($0.compactMap(part)) }
        let open = parts.flatMap { $0.contains("") ? nil : $0 }
        var unseen: [String] = [], isLeftOut = false
        for (path, url) in leftOut {
            guard let part = part(path) else { continue }
            var info = stat()
            if lstat(url.path, &info) == 0 {
                // A file kept as it was is read as it was.
                guard info.st_mode & S_IFMT == S_IFDIR else { continue }
                if let open {
                    isLeftOut = isLeftOut || part.isEmpty
                    guard open.contains(part) else { continue }
                }
            }
            unseen.append(path)
        }
        // Of a home left out whole, the parts that never were shown.
        return isLeftOut ? unseen + (open ?? []).sorted().map { home + "/" + $0 } : unseen
    }

    /// An amount of what the mirror is held to.
    struct Amount: Sendable, Equatable {
        /// Allocated bytes, not logical size: a sparse mirror file of any
        /// length costs only the blocks written.
        var bytes = 0
        /// Files and directories.
        var entries = 0
        /// Bytes the file system zero-fills on the way to writing one
        /// snapshot. A gap is punched once its file is written, so it never
        /// shows in the mirror's size, but it is allocated and freed all
        /// the same, and the file's owner chooses every gap.
        var fill = 0

        static func + (one: Amount, other: Amount) -> Amount {
            Amount(bytes: one.bytes + other.bytes, entries: one.entries + other.entries, fill: one.fill + other.fill)
        }

        func fits(_ limit: Amount) -> Bool {
            bytes <= limit.bytes && entries <= limit.entries && fill <= limit.fill
        }
    }

    /// Ceilings on one host's whole mirror, across every snapshot on a
    /// stream, and on what any one home has of it. Each snapshot is already
    /// bounded on its own, but the mirror keeps what it was sent until a
    /// later snapshot stops listing it, and an omitted path keeps its whole
    /// subtree, so without a total a host could add a little every poll and
    /// fill this Mac's disk. A ceiling never refuses a snapshot. What passes
    /// it is left out, and only of the homes that passed it, because one
    /// account decides what its own home costs and every account on the
    /// host reads through the same stream. A snapshot's gaps are held to
    /// the same number of bytes as the mirror and the home they are in.
    struct Budget: Sendable {
        let allocatedBytes: Int
        let entries: Int
        /// The most one home may have, however little the others use.
        let homeBytes: Int
        let homeEntries: Int

        init(allocatedBytes: Int, entries: Int, homeBytes: Int? = nil, homeEntries: Int? = nil) {
            self.allocatedBytes = allocatedBytes
            self.entries = entries
            self.homeBytes = homeBytes ?? allocatedBytes
            self.homeEntries = homeEntries ?? entries
        }

        /// An honest home's mirror is its live sessions' tails (each
        /// trimmed past 8 MB) plus whole databases and indexes of at most
        /// 16 MB, a few hundred megabytes at the very most.
        ///
        /// Every figure is above the most the bundled helper can put in one
        /// snapshot, per home and in all: 20 and 48 MB of chunks
        /// (HOME_BYTES_BUDGET in swarmbar-helper.py), 512 and 1,536 MB of
        /// gaps as `estimatedFill` counts them (HOME_FILL_BUDGET), and
        /// 16,384 and 131,072 records of a few blocks each
        /// (MAX_RECORDS_PER_HOME). Above rather than at it, because a file
        /// the helper holds back ships on a later snapshot, while one left
        /// out here is not shipped again until it changes shape or the
        /// stream ends. A home has entries for two such snapshots, since an
        /// omission can keep the last one's beside this one's, and the
        /// total is as many as any snapshot may list (RemoteSnapshot.Limits).
        static let standard = Budget(
            allocatedBytes: 2 * 1024 * 1024 * 1024, entries: 200_000,
            homeBytes: 1024 * 1024 * 1024, homeEntries: 2 * 16_384)

        var home: Amount { Amount(bytes: homeBytes, entries: homeEntries, fill: homeBytes) }

        /// What the homes that have to give way may have, when all of them
        /// would use `wants` and that would take the mirror past a total.
        /// The largest are cut to the level that keeps it there, and to no
        /// more than they wanted of anything, so that whatever each then
        /// takes instead the totals still hold. A home that is not cut is
        /// not here, and takes all it was going to. What lies outside every
        /// home, under the key nil, comes off the top.
        func cuts(_ wants: [Int?: Amount]) -> [Int: Amount] {
            let rest = wants[nil] ?? Amount()
            let each = wants.filter { $0.key != nil }.values
            let level = Amount(
                bytes: min(homeBytes, RemoteMirror.level(
                    each.map { min($0.bytes, homeBytes) }, within: allocatedBytes - rest.bytes)),
                entries: min(homeEntries, RemoteMirror.level(
                    each.map { min($0.entries, homeEntries) }, within: entries - rest.entries)),
                fill: min(homeBytes, RemoteMirror.level(each.map(\.fill), within: allocatedBytes)))
            var cuts: [Int: Amount] = [:]
            for (home, want) in wants {
                guard let home, !want.fits(level) else { continue }
                cuts[home] = Amount(
                    bytes: min(want.bytes, level.bytes), entries: min(want.entries, level.entries),
                    fill: min(want.fill, level.fill))
            }
            return cuts
        }
    }

    /// The most each of `wants` can be allowed for all of them to stay
    /// within `total`. Whoever wants less has it all, so only the largest
    /// are cut, and to the same level. Int.max when nobody has to be.
    static func level(_ wants: [Int], within total: Int) -> Int {
        var left = max(total, 0)
        for (index, want) in wants.sorted().enumerated() {
            let even = left / (wants.count - index)
            if want > even { return even }
            left -= want
        }
        return .max
    }

    /// One record of a snapshot as the budget sees it: whose it is, the
    /// directory it needs (its own, or its file's), and what its file takes
    /// beyond what stands there already.
    private struct Write {
        let home: Int
        let directory: String
        let cost: Amount
    }

    private static let block = 4096

    /// The most writing `record` over the file at `url` can add, if there
    /// is one there. What the mirror has already is not counted again: a
    /// file unchanged, or one that only has to stay, costs nothing. Each
    /// chunk can straddle one more block than its length fills, and no file
    /// takes more than its whole size, which is what it does take where
    /// holes cannot be punched.
    private func cost(of record: RemoteFileRecord, at url: URL) -> Amount {
        var info = stat()
        let stands = lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        if stands, !record.reset, record.chunks.isEmpty, Int(info.st_size) == record.size { return Amount() }
        let has = stands ? Int(info.st_blocks) * 512 : 0
        let whole = (record.size / Self.block + 1) * Self.block
        let chunks = record.chunks.reduce(record.reset ? 0 : has) {
            $0 + ($1.data.count / Self.block + 2) * Self.block
        }
        let after = punchFailureLogged.isClaimed ? whole : min(whole, chunks)
        return Amount(
            bytes: after - has + (stands ? 0 : Self.block), entries: stands ? 0 : 1,
            fill: Self.estimatedFill(record, from: stands && !record.reset ? Int(info.st_size) : 0))
    }

    /// Which of `writes`, by index, would take their home past its limit
    /// (its share, where `limits` gives it none of its own), and what every
    /// home has with the rest written. In order, so what a home listed
    /// first is what it keeps. A directory on the way that no record listed
    /// is an entry too, and the first write to need it pays. Only as many
    /// are remembered as the mirror may have: past that some home has to
    /// give way whatever the count, and a host sending many deep paths
    /// would otherwise turn the memory of them into gigabytes.
    private func admit(
        _ writes: [Write], holding: [Int?: Amount], limits: [Int: Amount]
    ) -> (refused: Set<Int>, using: [Int?: Amount]) {
        var refused = Set<Int>(), using = holding, present = Set<String>()
        for (index, write) in writes.enumerated() {
            var missing: [String] = [], directory = write.directory
            while directory.utf8.count > root.path.utf8.count, !present.contains(directory) {
                var info = stat()
                if lstat(directory, &info) == 0 {
                    present.insert(directory)
                    break
                }
                missing.append(directory)
                directory = Self.parent(directory)
            }
            let cost = write.cost + Amount(bytes: missing.count * Self.block, entries: missing.count)
            let after = (using[write.home] ?? Amount()) + cost
            if cost != Amount(), !after.fits(limits[write.home] ?? budget.home) {
                refused.insert(index)
                continue
            }
            if present.count < budget.entries { present.formUnion(missing) }
            using[write.home] = after
        }
        return (refused, using)
    }

    /// The directory a mirror path is in.
    private static func parent(_ path: String) -> String {
        path.utf8.lastIndex(of: slash).map { String(path[..<$0]) } ?? ""
    }

    /// How far past the last allocated block a write may land and still
    /// have APFS allocate the whole gap before it, measured on this Mac.
    static let zeroFillReach = 16 * 1024 * 1024

    /// The most the file system may zero-fill writing `record` over a file
    /// that ends at `end`: each gap before a chunk, up to `zeroFillReach`.
    /// Walked as `write` walks it, in offset order, skipping what it skips.
    /// A trim can fill once more per file, so the true figure is at most
    /// about twice this.
    static func estimatedFill(_ record: RemoteFileRecord, from end: Int) -> Int {
        var end = end, fill = 0
        for chunk in record.chunks.sorted(by: { $0.offset < $1.offset }) {
            guard chunk.data.count <= maxFileBytes, chunk.offset <= maxFileBytes - chunk.data.count
            else { continue }
            if chunk.offset > end { fill += min(chunk.offset - end, zeroFillReach) }
            end = max(end, chunk.offset + chunk.data.count)
        }
        return fill
    }

    /// What the mirror holds now, whoever's it is.
    func usage() -> Amount {
        holdings(homes: [:])[nil] ?? Amount()
    }

    /// What the mirror holds now for each home, and under nil for what is
    /// in none. `homes` gives each home's index by its directory's key.
    private func holdings(homes: [[UInt8]: Int]) -> [Int?: Amount] {
        var held: [Int?: Amount] = [:]
        walk(homes: homes) { _, info, home in
            held[home, default: Amount()].entries += 1
            held[home, default: Amount()].bytes += Int(info.st_blocks) * 512
        }
        return held
    }

    /// The names in a directory, each as the file system has it.
    ///
    /// Read with readdir, because FileManager.contentsOfDirectory(atPath:)
    /// leaves out a U+FEFF that opens a name, and so do its enumerator by
    /// path and `subpaths`. A file called so was then looked for under a name
    /// nothing has, and passed over: not counted, not swept, one more of them
    /// at every poll. A directory called nothing else came back as an empty
    /// name, which joined to its own directory's path is that directory
    /// again, and so on until the stack or the path ran out. An account on a
    /// host only had to make one to end the app. (The lists that give URLs
    /// name everything as it is, tried with every kind of character there
    /// is, and are what the monitors use.)
    static func names(in directory: String) throws -> [String] {
        guard let stream = opendir(directory) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                // Cut short is not the end.
                guard errno == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            // One that is not UTF-8 is nothing the mirror wrote, and no
            // String could name it.
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(validating: $0.prefix(length), as: UTF8.self) }
            if let name, name != ".", name != ".." { names.append(name) }
        }
    }

    /// Every entry beneath `start`, the whole mirror when it is nil, and the
    /// home it is in, a home's own directory included, read with lstat so
    /// nothing outside the mirror is ever looked at.
    ///
    /// What is still to be listed is kept in a list, not on the stack. This
    /// runs on a task's, of half a megabyte, and how deep a tree goes is not
    /// for the mirror to say when something else put it there. It is
    /// followed no deeper than the mirror itself writes.
    private func walk(from start: String? = nil, homes: [[UInt8]: Int] = [:], _ visit: (String, stat, Int?) -> Void) {
        var pending: [(directory: String, depth: Int, home: Int?)] = [(start ?? root.path, 0, nil)]
        while let (directory, depth, home) = pending.popLast() {
            for name in (try? Self.names(in: directory)) ?? [] {
                let path = directory + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                let isDirectory = info.st_mode & S_IFMT == S_IFDIR
                let inside = isDirectory ? homes[Self.foldedKey(path)] ?? home : home
                visit(path, info, inside)
                if isDirectory, depth + 1 < Self.maxDepth { pending.append((path, depth + 1, inside)) }
            }
        }
    }

    /// Takes the oldest files of each home holding more than its limit out
    /// of the mirror, and then directories left empty, until it does not. A
    /// home's newest files stay, and only its own go. Returns the files
    /// removed, by key, and tells `removing` whose each was.
    private func evict(
        homes: [[UInt8]: Int], holding: inout [Int?: Amount], to limits: [Int: Amount], removing: (Int) -> Void
    ) -> Set<[UInt8]> {
        func fits(_ home: Int) -> Bool { limits[home].map { (holding[home] ?? Amount()).fits($0) } ?? true }
        let over = limits.keys.filter { !fits($0) }
        guard !over.isEmpty else { return [] }
        var files: [(home: Int, path: String, bytes: Int, modified: Int)] = []
        var directories: [(home: Int, path: String)] = []
        walk(homes: homes) { path, info, home in
            guard let home, over.contains(home) else { return }
            if info.st_mode & S_IFMT == S_IFDIR {
                directories.append((home, path))
            } else {
                files.append((home, path, Int(info.st_blocks) * 512, info.st_mtimespec.tv_sec))
            }
        }
        var removed = Set<[UInt8]>()
        for file in files.sorted(by: { $0.modified < $1.modified }) where !fits(file.home) {
            guard unlink(file.path) == 0 else { continue }
            removed.insert(Self.foldedKey(file.path))
            removing(file.home)
            holding[file.home, default: Amount()].bytes -= file.bytes
            holding[file.home, default: Amount()].entries -= 1
        }
        // Deepest first. rmdir leaves alone any that still holds something.
        for directory in directories.sorted(by: { $0.path.utf8.count > $1.path.utf8.count })
        where !fits(directory.home) {
            if rmdir(directory.path) == 0 { holding[directory.home, default: Amount()].entries -= 1 }
        }
        return removed
    }

    /// The paths a snapshot accounts for, and every directory on the way
    /// to one. Kept as the paths themselves, sorted, rather than as a set
    /// of every ancestor: a set costs each path its depth times its length,
    /// which a host sending many deep paths turns into gigabytes, while
    /// this costs the paths' own bytes and finds an ancestor by binary
    /// search.
    ///
    /// Compared by `foldedKey`, so an entry is found under whatever spelling
    /// it was stored. An entry is stored under its first one, and a
    /// directory can be two of the host's here (projects named App and
    /// app), each with files listed under its own. A slash never folds or
    /// reorders, so the key of an ancestor is a prefix of the key of
    /// anything beneath it, cut at a slash, even when the next component
    /// opens with a combining mark.
    private struct Kept {
        private let keys: [[UInt8]]

        init(keys: [[UInt8]]) {
            self.keys = keys.sorted { $0.lexicographicallyPrecedes($1) }
        }

        /// True for a path listed or for any directory above one.
        func contains(_ key: [UInt8]) -> Bool {
            count(key) > 0 || hasBeneath(key)
        }

        /// How many times `key` itself is listed, counted only as far as 2.
        func count(_ key: [UInt8]) -> Int {
            guard let found = first(atLeast: key), keys[found] == key else { return 0 }
            return found + 1 < keys.count && keys[found + 1] == key ? 2 : 1
        }

        /// Whether any key lies beneath `key`.
        func hasBeneath(_ key: [UInt8]) -> Bool {
            let prefix = key + [RemoteMirror.slash]
            guard let found = first(atLeast: prefix) else { return false }
            return keys[found].starts(with: prefix)
        }

        /// The index of the first key not ordered before `key`.
        private func first(atLeast key: [UInt8]) -> Int? {
            var low = 0, high = keys.count
            while low < high {
                let middle = (low + high) / 2
                if keys[middle].lexicographicallyPrecedes(key) { low = middle + 1 } else { high = middle }
            }
            return low < keys.count ? low : nil
        }
    }

    /// Removes everything in the mirror that the snapshot no longer
    /// lists. Never follows a symlink: the mirror only ever writes regular
    /// files and directories, so a link is foreign and is removed as an
    /// entry, leaving its target alone. An omitted path keeps its whole
    /// subtree, because the helper could not look there this time and that
    /// is not the same as there being nothing to see. A kept path that is
    /// neither a directory nor a file this snapshot ships or omits is a file
    /// standing where a directory belongs, and goes too. All of them by
    /// key, as for Kept.
    ///
    /// Goes into no directory but one that is kept, so no deeper than the
    /// paths that are, and like `walk` needs no more stack for a deep one.
    private func sweep(keep: Kept, omitted: Set<[UInt8]>, files: Set<[UInt8]>) throws {
        let fm = FileManager.default
        var pending = [root.path]
        while let directory = pending.popLast() {
            guard directory == root.path || Self.isBeneath(Array(directory.utf8), Array(root.path.utf8)) else {
                throw RemoteMirrorError.outsideMirror(directory)
            }
            let names: [String]
            do {
                names = try Self.names(in: directory)
            } catch {
                // Logged, not thrown: what cannot be listed cannot be swept,
                // and the writes that follow are still right.
                SwarmLog.log("SwarmBar: cannot list mirror directory \(directory): \(error)")
                continue
            }
            for name in names {
                let path = directory + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                let type = info.st_mode & S_IFMT, key = Self.foldedKey(path)
                if type == S_IFLNK || !keep.contains(key) {
                    try fm.removeItem(atPath: path)
                } else if type == S_IFDIR {
                    if !omitted.contains(key) { pending.append(path) }
                } else if !files.contains(key) && !omitted.contains(key) {
                    try fm.removeItem(atPath: path)
                }
            }
        }
    }

    /// Creates a directory and any missing parents, once nothing on the
    /// way to it is a symlink.
    private func createDirectory(_ url: URL) throws {
        // The root itself is allowed, as the parent of a top-level file.
        guard Array(url.path.utf8) == Array(root.path.utf8) || contains(url) else {
            throw RemoteMirrorError.outsideMirror(url.path)
        }
        // A file standing on the way, which a name folding onto another
        // record's can leave there, is that record's conflict alone.
        guard try clearLinks(to: url.path, including: true) else {
            throw RemoteMirrorError.conflict(url.path)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Removes any symlink between `root` and `path`, and `path` itself when
    /// `including`. lstat only declines to follow the LAST component, so a
    /// link standing in for an ancestor would carry a sweep or a write out
    /// of the mirror while every check on the final path passed. The mirror
    /// never makes a link, so whichever one is found is foreign; it goes as
    /// an entry and its target is never touched. Returns false when a
    /// component is something other than a directory, which `path` cannot
    /// sit beneath.
    @discardableResult
    private func clearLinks(to path: String, including: Bool) throws -> Bool {
        let base = Array(root.path.utf8)
        guard let rest = Self.beneath(Array(path.utf8), base) else { return false }
        var components = rest.split(separator: Self.slash)
        if !including { components = components.dropLast() }
        var bytes = base
        for component in components {
            bytes.append(Self.slash)
            bytes.append(contentsOf: component)
            let current = String(decoding: bytes, as: UTF8.self)
            var info = stat()
            guard lstat(current, &info) == 0 else { return true }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                continue
            case S_IFLNK:
                try FileManager.default.removeItem(atPath: current)
                return true
            default:
                return false
            }
        }
        return true
    }

    /// Writes one record, and says why for each of its chunks it could not.
    private func write(_ record: RemoteFileRecord, to url: URL) throws -> [String] {
        let fm = FileManager.default
        guard contains(url) else { throw RemoteMirrorError.outsideMirror(record.path) }
        try createDirectory(url.deletingLastPathComponent())

        var info = stat()
        var present = lstat(url.path, &info) == 0
        if present && info.st_mode & S_IFMT == S_IFDIR {
            // The sweep has already emptied a directory this snapshot no
            // longer lists beneath here, so an honest change from directory
            // to file still lands. One that is not empty is another
            // record's, reached through a name that folds onto this one,
            // and is never deleted for this file's sake.
            guard rmdir(url.path) == 0 else { throw RemoteMirrorError.conflict(record.path) }
            present = false
        } else if present && info.st_mode & S_IFMT != S_IFREG {
            // Writing through a symlink would land outside the mirror.
            try fm.removeItem(atPath: url.path)
            present = false
        }
        if !present {
            guard fm.createFile(atPath: url.path, contents: nil) else {
                if errno == ENAMETOOLONG || errno == EILSEQ {
                    throw RemoteMirrorError.nameRefused(record.path)
                }
                throw RemoteMirrorError.cannotCreate(record.path)
            }
        }

        var refusals: [String] = []
        let unchanged = present && !record.reset && record.chunks.isEmpty && Int(info.st_size) == record.size
        if !unchanged {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            if record.reset {
                try handle.truncate(atOffset: 0)
            }
            // Where the file ends as each chunk lands. A chunk past it
            // leaves a gap that should be a hole and, on APFS, is not. In
            // offset order, or a later chunk listed first would open a gap
            // over bytes an earlier one is about to write, and the punch
            // would erase them.
            var end = record.reset || !present ? 0 : UInt64(info.st_size)
            var gaps: [(UInt64, UInt64)] = []
            for chunk in record.chunks.sorted(by: { $0.offset < $1.offset }) {
                // Also catches an end that would overflow, since a chunk's
                // data is never larger than the limit itself.
                guard chunk.data.count <= Self.maxFileBytes,
                      chunk.offset <= Self.maxFileBytes - chunk.data.count
                else {
                    refusals.append("a chunk's end is past the mirror's \(Self.maxFileBytes) byte limit: "
                        + "offset \(chunk.offset), \(chunk.data.count) bytes")
                    continue
                }
                let offset = UInt64(chunk.offset), chunkEnd = offset + UInt64(chunk.data.count)
                if offset > end { gaps.append((end, offset)) }
                // What a file grows by is given its room before it is
                // written. Past the file's end, APFS gives even a small
                // write an extent of 64 KB or more, and keeps it once the
                // times below are set (measured: 82 KB of a transcript took
                // 1.1 MB after twelve such writes).
                if present, !record.reset, offset == end {
                    Self.reserve(handle, from: end, to: chunkEnd)
                }
                try handle.seek(toOffset: offset)
                try handle.write(contentsOf: chunk.data)
                end = max(end, chunkEnd)
            }
            // Extending leaves a hole, which reads back as zeros and costs
            // no disk.
            try handle.truncate(atOffset: UInt64(record.size))
            for (from, to) in gaps {
                punchHole(handle, from: from, to: min(to, UInt64(record.size)))
            }
            if !Self.isWhole(record) {
                try trimIfOversized(handle, size: record.size)
            }
        }

        // After the writes, which bump mtime.
        let attributes = Self.times(
            modified: PlausibleDate.epoch(record.mtime),
            created: record.created.flatMap { PlausibleDate.epoch($0) }
                ?? PlausibleDate.check(Self.headTimestamp(record)))
        if !attributes.isEmpty {
            try fm.setAttributes(attributes, ofItemAtPath: url.path)
        }
        return refusals
    }

    /// Sets aside the blocks a file ending at `end` needs to reach `newEnd`,
    /// past the one it ends in, and no more: a block for every growth,
    /// whatever its size, comes to more than writing without any of this.
    ///
    /// The file does not get longer. Extending it gives the same room, but
    /// shows its new size before the bytes are there, and the size is what
    /// a reader takes for how much of the file it has. Best effort, like
    /// punchHole: where it is refused, the write takes what it would have.
    static func reserve(_ handle: FileHandle, from end: UInt64, to newEnd: UInt64) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return }
        let block = UInt64(max(info.st_blksize, 512))
        let covered = (end + block - 1) / block * block
        guard newEnd > covered else { return }
        var room = fstore_t(
            fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
            fst_length: off_t(newEnd - covered), fst_bytesalloc: 0)
        _ = fcntl(handle.fileDescriptor, F_PREALLOCATE, &room)
    }

    /// The times to stamp on a mirror entry. The readers date sessions by
    /// them, and the host names them, so each has already been held to
    /// PlausibleDate's range: one outside it is left off, and the entry
    /// keeps the time it was written here rather than a far-future date
    /// that no discovery window would ever age out.
    private static func times(modified: Date?, created: Date?) -> [FileAttributeKey: Any] {
        var attributes: [FileAttributeKey: Any] = [:]
        if let modified { attributes[.modificationDate] = modified }
        if let created { attributes[.creationDate] = created }
        return attributes
    }

    static let unheldReason = "this Mac's mirror cannot hold its name, or a path as long or deep"

    /// Why a record would make a mirror file past `maxFileBytes`, or one
    /// that is not the host's, or nil when it would do neither. A chunk
    /// ending past the limit is skipped in `write` instead, like one whose
    /// end overflows.
    private static func oversizeReason(_ record: RemoteFileRecord) -> String? {
        if record.size > maxFileBytes {
            return "\(record.size) bytes is over the mirror's \(maxFileBytes) byte limit"
        }
        let carried = record.chunks.reduce(0) { $0 + $1.data.count }
        if carried > maxRecordBytes {
            return "its chunks carry \(carried) bytes, over the \(maxRecordBytes) byte limit for one record"
        }
        // The helper ships one chunk (whole, tail or growth) or a head at
        // offset zero and a tail. Any other layout is from no helper
        // SwarmBar ships, and every gap in it costs this Mac a zero-fill.
        let chunks = record.chunks
        if chunks.count > 2 || (chunks.count == 2 && !chunks.contains { $0.offset == 0 }) {
            return "its \(chunks.count) chunks are laid out as no SwarmBar helper ships them"
        }
        // The last chunk runs to the file's end, unless the file shrank
        // between the helper's look at it and its read. What is missing
        // would be zeros here, under a size that says it was read. Not
        // added up, since the host may name any offset.
        if !chunks.isEmpty, chunks.allSatisfy({ $0.offset < record.size - $0.data.count }) {
            return "its bytes stop short of the \(record.size) the file had"
        }
        return nil
    }

    /// Whether `apply` leaves this record's mirror copy as it was, wholly
    /// (one oversized or misshapen, an omission) or in part (a chunk whose
    /// end is past `maxFileBytes`, which `write` skips). Either way the
    /// mirror cannot vouch that its copy is what the host holds now
    /// (RemoteStateVouch).
    nonisolated static func keepsOldCopy(of record: RemoteFileRecord) -> Bool {
        oversizeReason(record) != nil || record.chunks.contains { chunk in
            chunk.data.count > maxFileBytes || chunk.offset > maxFileBytes - chunk.data.count
        }
    }

    /// True when one chunk carries the whole file. That is the helper's
    /// "whole" mode (JSON indexes and sqlite databases, bounded by the
    /// helper's own ceiling), and keeping only the last 4 MB of a database
    /// would corrupt it rather than bound it.
    private static func isWhole(_ record: RemoteFileRecord) -> Bool {
        record.chunks.contains { $0.offset == 0 && $0.data.count >= record.size }
    }

    /// Rewrites an oversized file to hold only its last `trimKeepBytes`, at
    /// the same offsets, plus its first line. The tail is all a tail reader
    /// ever takes. The first line is kept too because the helper ships it
    /// once, on a fresh ship, and Codex's session_meta lives there: losing
    /// it to a trim would leave the row without a project for the rest of
    /// the connection.
    private func trimIfOversized(_ handle: FileHandle, size: Int) throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0,
              Int(info.st_blocks) * 512 > Self.trimThresholdBytes,
              size > Self.trimKeepBytes
        else { return }

        let keepFrom = size - Self.trimKeepBytes
        try handle.seek(toOffset: 0)
        let window = try handle.read(upToCount: min(CodexMonitor.maxHeadBytes, keepFrom)) ?? Data()
        var head = Data()
        // A leading zero is a hole, never the start of a record.
        if window.first != 0, let newline = window.firstIndex(of: UInt8(ascii: "\n")) {
            head = window[...newline]
        }
        try handle.seek(toOffset: UInt64(keepFrom))
        let tail = try handle.readToEnd() ?? Data()

        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: head)
        try handle.seek(toOffset: UInt64(keepFrom))
        try handle.write(contentsOf: tail)
        try handle.truncate(atOffset: UInt64(size))
        punchHole(handle, from: UInt64(head.count), to: UInt64(keepFrom))
    }

    /// Deallocates a range the mirror never wrote. APFS zero-fills the gap
    /// whenever a write lands less than 16 MB past the last allocated
    /// block, measured on this Mac, so a 10 MB transcript shipped as a head
    /// and a tail would otherwise occupy all 10 MB and the mirror would be
    /// a full copy after all. F_PUNCHHOLE takes whole blocks, so the range
    /// is narrowed to them and the partial blocks at either edge stay as
    /// allocated zeros. Best effort: a volume that refuses it still holds
    /// the right bytes, only more of them, and the trim then fires sooner.
    private func punchHole(_ handle: FileHandle, from: UInt64, to: UInt64) {
        guard punchesHoles else {
            _ = punchFailureLogged.claim()
            return
        }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return }
        let block = UInt64(max(info.st_blksize, 512))
        let start = (from + block - 1) / block * block
        let stop = to / block * block
        guard stop > start else { return }
        var hole = fpunchhole_t(
            fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(stop - start))
        if fcntl(handle.fileDescriptor, F_PUNCHHOLE, &hole) != 0 {
            let reason = String(cString: strerror(errno))
            if punchFailureLogged.claim() {
                SwarmLog.log("SwarmBar: mirror at \(root.path) cannot punch holes (\(reason)); files stay dense")
            }
        }
    }

    /// The first top-level `timestamp` among the complete lines of a chunk
    /// at offset zero. Linux reports no birth time, and the transcript's own
    /// records are the platform-neutral start. Not just the first line:
    /// most Claude transcripts open with a `last-prompt` record that has no
    /// timestamp, and the helper ships the head through the first line that
    /// does.
    ///
    /// Among the first `maxHeadLines` only, and none that opens no object is
    /// decoded: the file's owner chooses how a head of a megabyte splits
    /// into lines, and each one decoded holds up every other home's poll.
    /// Nor is one given to the parser that it may not come back from
    /// (BoundedRead.json): three kilobytes of nested lists ended the app.
    private static func headTimestamp(_ record: RemoteFileRecord) -> Date? {
        guard let chunk = record.chunks.first(where: { $0.offset == 0 }),
              chunk.data.first == UInt8(ascii: "{")
        else { return nil }
        let window = chunk.data.prefix(CodexMonitor.maxHeadBytes)
        var start = window.startIndex
        for _ in 0..<maxHeadLines {
            guard let newline = window[start...].firstIndex(of: UInt8(ascii: "\n")) else { return nil }
            if window[start] == UInt8(ascii: "{"),
               let line = autoreleasepool(invoking: { BoundedRead.json(window[start..<newline]) }) as? [String: Any],
               let stamp = line["timestamp"] as? String,
               let date = ClaudeSessionParser.date(stamp) {
                return date
            }
            start = window.index(after: newline)
        }
        return nil
    }
}

/// What a mirror remembers between the snapshots of one stream.
private final class StreamNotes: Sendable {
    struct Notes {
        /// Whether a snapshot of this stream has been applied.
        var begun = false
        /// What the newest snapshot listed, while the files here are as it
        /// left them. Nil as the next one is written, and after one that
        /// failed.
        var whole: RemoteSnapshot?
        /// What that one read. Nil whenever it is.
        var read: RemoteStateVouch.Index?
        /// See RemoteMirror.behind.
        var behind: Set<String> = []
        /// The homes the newest snapshot listed that are not read
        /// (RemoteMirror.sharedHomes).
        var sharedHomes: Set<String> = []
        /// See RemoteMirror.unseen(by:). Every home the newest snapshot
        /// listed and that is read has a place here, by its path, though it
        /// be empty.
        var unseen: [String: [String]] = [:]
        /// Which home each home directory here was last written for, by the
        /// directory's key.
        var writers: [[UInt8]: Writer] = [:]
    }

    struct Writer {
        /// The home's exact path on the host, in UTF-8, since a String
        /// equals another whose accents are composed differently.
        let home: [UInt8]
        /// Its directory here.
        let place: String
    }

    /// Held by whoever writes a snapshot to the mirror, and by whoever reads
    /// one there outside a poll (RemoteMirror.betweenSnapshots). The notes
    /// themselves need no turn.
    let turn = NSLock()

    private let stored = Mutex(Notes())

    var current: Notes {
        get { stored.withLock { $0 } }
        set { stored.withLock { $0 = newValue } }
    }
}

/// A one-way flag that hands out a single `true`, however many copies of a
/// mirror and however many threads ask.
private final class PunchFailureFlag: Sendable {
    private let claimed = Mutex(false)

    var isClaimed: Bool { claimed.withLock { $0 } }

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}
