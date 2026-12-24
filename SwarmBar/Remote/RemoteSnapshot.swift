import Foundation

/// One run of a file's bytes at its true offset. On the wire it is
/// `[offset, base64]`. The bytes are written back exactly where they came
/// from and never adjusted: a tail chunk deliberately starts one byte early
/// on the newline that ends the previous record, and it runs through the
/// file's true size, half-written last line included.
struct RemoteChunk: Sendable, Equatable {
    let offset: Int
    let data: Data
}

extension RemoteChunk: Decodable {
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        let offset = try container.decode(Int.self)
        let encoded = try container.decode(String.self)
        // A bad offset or bad base64 fails the whole snapshot. Writing what
        // could be salvaged would leave the mirror holding bytes the helper
        // believes it shipped differently, and the next growth chunk would
        // land on top of them.
        guard offset >= 0 else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "negative chunk offset \(offset)")
        }
        guard let data = Data(base64Encoded: encoded) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "chunk is not base64")
        }
        self.init(offset: offset, data: data)
    }
}

/// One agent state file in the manifest. A file with no chunks is
/// unchanged since the last snapshot on this stream, but it is still
/// listed, because the listing is what tells the mirror the file still
/// exists.
struct RemoteFileRecord: Sendable, Equatable {
    let path: String
    let size: Int
    let mtime: TimeInterval
    /// Birth time where the remote records one (Darwin), else nil. Linux's
    /// st_ctime is not offered in its place because every write refreshes
    /// it, so it is really the last write.
    let created: TimeInterval?
    /// Discard whatever the mirror holds for this path before writing.
    let reset: Bool
    let chunks: [RemoteChunk]
    /// Set on the first record of a file after snapshots that left it out,
    /// unless it ships whole: when the file last changed as the helper sent
    /// it before that, which is what this record goes on from. Nil from an
    /// older helper, which ships such a file whole.
    var since: TimeInterval? = nil

    /// The file as it was listed, without the bytes that came along.
    var asListed: RemoteFileRecord {
        RemoteFileRecord(
            path: path, size: size, mtime: mtime, created: created, reset: reset, chunks: [], since: since)
    }
}

extension RemoteFileRecord: Decodable {
    enum CodingKeys: String, CodingKey {
        case path, size, mtime, created, reset, chunks, since
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let size = try container.decode(Int.self, forKey: .size)
        // Rejected like a negative offset: the mirror truncates to `size`,
        // and there is no honest file of negative length to make.
        guard size >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .size, in: container, debugDescription: "negative file size \(size)")
        }
        self.init(
            path: try container.decode(String.self, forKey: .path),
            size: size,
            mtime: try container.decode(TimeInterval.self, forKey: .mtime),
            created: try container.decodeIfPresent(TimeInterval.self, forKey: .created),
            reset: try container.decode(Bool.self, forKey: .reset),
            chunks: try container.decode([RemoteChunk].self, forKey: .chunks),
            since: try container.decodeIfPresent(TimeInterval.self, forKey: .since))
    }
}

/// A directory the mirror must hold: every ancestor of a shipped file
/// between it and its home, and any directory a tool's monitor lists.
struct RemoteDirRecord: Decodable, Sendable, Equatable {
    let path: String
    let mtime: TimeInterval
    let created: TimeInterval?
}

/// A file the helper found but could not ship this time, or a directory it
/// did not get through. It says nothing about the session, so the mirror
/// keeps whatever it already holds.
struct RemoteOmission: Decodable, Sendable, Equatable {
    let path: String
    let reason: String
    /// Set when all that was left out of `path`, a home, lies in these
    /// directories of it. Nil from an older helper, and wherever it cannot
    /// say. Only for reading a reply: RemoteSnapshot.decode turns such an
    /// omission into one for each of them.
    var only: [String]? = nil

    /// What was left out, a path at a time.
    var each: [RemoteOmission] {
        (only ?? [path]).map { RemoteOmission(path: $0, reason: reason) }
    }
}

/// A home the helper scanned, and the user who owns it.
struct RemoteHome: Decodable, Sendable, Equatable {
    let path: String
    /// The owner, spelled exactly as the helper spells the user of a
    /// process and of `processes_over`. For matching those and never for
    /// showing: what a person reads is `ownerLabel`.
    let user: String

    /// The longest name taken for an account's, in UTF-8 bytes. Linux makes
    /// none past 32 characters, and a directory account spelled with its
    /// domain runs to several dozen.
    static let maxOwnerBytes = 128

    /// `user` when it can be an account's name: short, not blank, and one
    /// line of text that shows as itself. The helper decides what it sends,
    /// and a name of megabytes, or one with line breaks or bidi marks in
    /// it, went into every badge, reply heading and banner of the home's
    /// rows. Nil for such a name: the home is still read, but nobody can be
    /// told whose it is, so its rows say so and take no keys or reply.
    var owner: String? {
        guard user.utf8.count <= Self.maxOwnerBytes,
              !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              DisplayText.line(user) == user
        else { return nil }
        return user
    }

    /// Who the home's rows say it belongs to. Never empty: a row that named
    /// nobody would read as the person's own.
    var ownerLabel: String { owner ?? Self.unnamedOwner }

    static let unnamedOwner = "unknown user"

    /// Whether `account` owns this home, told as `RemoteProcessRecord.isRun`
    /// tells whose a process is.
    func isOwned(by account: String) -> Bool { ExactName(user) == ExactName(account) }
}

/// The tmux pane an agent runs in, which is how keystrokes reach it.
struct RemotePane: Codable, Sendable, Hashable {
    let socket: String
    let id: String
}

struct RemoteProcessRecord: Sendable, Equatable {
    let pid: Int
    let ppid: Int
    let user: String
    /// The resolved agent name, so a BearCode process reads `bearcode`
    /// rather than the `node` that ps reports.
    let comm: String
    let args: String
    let cwd: String
    /// Empty when the process has no controlling terminal.
    let tty: String
    let pane: RemotePane?
    let open: [String]
    /// True when the helper could not read this process's open files, so
    /// an empty `open` means unknown rather than none.
    let openFailed: Bool
    /// When the process started, as the helper's process_start token. Sent
    /// only for the Kimi family, whose sessions are bound to a process by
    /// pid and start time (RemoteProcessBinding). Nil from an older helper.
    var started: String? = nil
    /// When the process started, in seconds since 1970 by the host's clock.
    /// Sent only for Claude Code and Grok, whose session records name their
    /// process by pid, so a recorded pid is held to having started no later
    /// than its record (RemoteProcessFacts.isAgent), as ProcessIdentity
    /// holds it on this Mac. Nil from an older helper, or when the helper
    /// could not read it.
    var startedAt: TimeInterval? = nil
    /// Whether this is the server in the background that Codex runs a home's
    /// sessions in, and one the helper can answer through (its codex_answer).
    /// It has no terminal, so its sessions take an answer with no pane and no
    /// reply at all. False from a helper that cannot, which does not say.
    var isServer = false
    /// The pid of the nearest agent that started this one, directly or
    /// through other processes. With it an agent and its launcher or worker,
    /// which are one agent, are told from two that share a pane
    /// (`RemoteSnapshot.agentsSharingAPane`).
    var agentAbove: Int? = nil

    /// Whether `owner` runs this process. By the names' bytes, as the host
    /// tells accounts apart: a String equals another whose accents are
    /// composed differently, and that is another account's.
    func isRun(by owner: String) -> Bool { ExactName(user) == ExactName(owner) }

    /// The longest agent's name or start time, and the longest pane, taken
    /// from a host, in UTF-8 bytes. The main actor compares these at every
    /// poll and wherever a row is drawn, and to find that half a megabyte of
    /// combining marks is not "claude" takes it seconds. No agent's name is
    /// past ten characters, and no socket's path past 108.
    private static let maxWordBytes = 64, maxPaneBytes = 256
}

extension RemoteProcessRecord: Decodable {
    enum CodingKeys: String, CodingKey {
        case pid, ppid, user, comm, args, cwd, tty, pane, open, started
        case openFailed = "open_failed"
        case startedAt = "started_at"
        case isServer = "server"
        case agentAbove = "agent_above"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let pid = try container.decode(Int.self, forKey: .pid)
        let ppid = try container.decode(Int.self, forKey: .ppid)
        // Rejected like a negative size: every process id is a pid_t on the
        // host, so a number outside one is no process at all, and a pid
        // handed on past here is narrowed to pid_t by the monitors. A ppid
        // of 0 is real (a process the kernel itself started); a pid of 0 or
        // less never names one process.
        guard pid > 0, pid <= Int(pid_t.max) else {
            throw DecodingError.dataCorruptedError(
                forKey: .pid, in: container, debugDescription: "pid \(pid) is not a process id")
        }
        guard ppid >= 0, ppid <= Int(pid_t.max) else {
            throw DecodingError.dataCorruptedError(
                forKey: .ppid, in: container, debugDescription: "ppid \(ppid) is not a process id")
        }
        self.init(
            pid: pid,
            ppid: ppid,
            user: try container.decode(String.self, forKey: .user),
            // One no agent has is left as no name.
            comm: Self.short(try container.decode(String.self, forKey: .comm)) ?? "",
            args: try container.decode(String.self, forKey: .args),
            cwd: try container.decode(String.self, forKey: .cwd),
            tty: try container.decode(String.self, forKey: .tty),
            pane: try container.decodeIfPresent(RemotePane.self, forKey: .pane).flatMap {
                $0.socket.utf8.count + $0.id.utf8.count <= Self.maxPaneBytes ? $0 : nil
            },
            open: try container.decode([String].self, forKey: .open),
            // The helper only sends the key when the read failed.
            openFailed: try container.decodeIfPresent(Bool.self, forKey: .openFailed) ?? false,
            // Anything but a short string is no start time, never a failed
            // snapshot: it only decides whether keys may be aimed.
            started: Self.short((try? container.decodeIfPresent(String.self, forKey: .started)) ?? nil),
            // The same: anything but a finite number is no start time.
            startedAt: ((try? container.decodeIfPresent(Double.self, forKey: .startedAt)) ?? nil)
                .flatMap { $0.isFinite ? $0 : nil },
            // And these: they only decide where an answer may go.
            isServer: (try? container.decodeIfPresent(Bool.self, forKey: .isServer)) == true,
            agentAbove: (try? container.decodeIfPresent(Int.self, forKey: .agentAbove)) ?? nil)
    }

    private static func short(_ word: String?) -> String? {
        word.flatMap { $0.utf8.count <= maxWordBytes ? $0 : nil }
    }
}

/// Protocol 3. The helper ships bytes and never verdicts: the files land in
/// a RemoteMirror, and the same readers the local monitors use run against
/// it, so there is no second parser to drift.
struct RemoteSnapshot: Decodable, Sendable {
    /// Which snapshot this is, on this Mac alone, so that what was worked
    /// out of one is not taken for another's. Nothing in it can say that,
    /// since the host decides every field.
    var id = UUID()
    let ok: Bool
    let protocolVersion: Int
    /// Fixed for the life of one helper process. A new value means the
    /// helper restarted and every chunk it sends is relative to nothing the
    /// mirror holds.
    let stream: String
    let hostname: String
    let system: String
    let now: TimeInterval
    let homes: [RemoteHome]
    var files: [RemoteFileRecord]
    let dirs: [RemoteDirRecord]
    var omitted: [RemoteOmission]
    let warnings: [String]
    let processes: [RemoteProcessRecord]
    /// True when `ps` itself failed on the remote. An empty process list
    /// is otherwise indistinguishable from "no agents running", and BSD
    /// `ps` rejecting a GNU flag produces exactly that empty list.
    let processesFailed: Bool
    /// Users whose agent processes the helper left out, over its budget
    /// (any user may name a process after an agent, as many times as they
    /// like). Their table was not looked at, so their homes keep their last
    /// reading rather than reading as no agent running. Nil from an older
    /// helper.
    var processesOver: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case ok, stream, hostname, system, now, homes, files, dirs, omitted, warnings, processes
        case protocolVersion = "protocol"
        case processesFailed = "processes_failed"
        case processesOver = "processes_over"
    }

    /// Fixed ceilings on what one snapshot may hold. The remote host decides
    /// every byte of a reply, so without them it would decide how much
    /// memory the Mac allocates too.
    struct Limits: Sendable {
        /// The whole reply line, checked before anything decodes it.
        let lineBytes: Int
        /// Every listed thing: homes, files, chunks, dirs, omissions,
        /// warnings, processes and their open files, and the users whose
        /// processes were left out.
        let records: Int
        /// Every chunk's decoded bytes, summed.
        let chunkBytes: Int

        /// Far above an honest snapshot, which runs to a few megabytes on a
        /// busy host. The helper ships a whole file only up to 16 MB and a
        /// tail only up to 4 MB, so even a first snapshot of a host with
        /// dozens of live sessions sits well inside these, while a hostile
        /// host can no longer ask for gigabytes.
        static let standard = Limits(
            lineBytes: 256 * 1024 * 1024,
            records: 200_000,
            chunkBytes: 192 * 1024 * 1024)
    }

    static func decode(_ data: Data, limits: Limits = .standard) throws -> RemoteSnapshot {
        guard data.count <= limits.lineBytes else {
            throw RemoteSnapshotError.tooLarge(
                "reply of \(data.count) bytes is over the \(limits.lineBytes) byte limit")
        }
        var snapshot = try JSONDecoder().decode(RemoteSnapshot.self, from: data)
        snapshot.omitted = snapshot.omitted.flatMap(\.each)
        let records = snapshot.homes.count + snapshot.files.count + snapshot.dirs.count
            + snapshot.omitted.count + snapshot.warnings.count + snapshot.processes.count
            + snapshot.files.reduce(0) { $0 + $1.chunks.count }
            + snapshot.processes.reduce(0) { $0 + $1.open.count }
            + (snapshot.processesOver?.count ?? 0)
        guard records <= limits.records else {
            throw RemoteSnapshotError.tooLarge("\(records) records is over the \(limits.records) limit")
        }
        let chunkBytes = snapshot.files.reduce(0) { total, file in
            file.chunks.reduce(total) { $0 + $1.data.count }
        }
        guard chunkBytes <= limits.chunkBytes else {
            throw RemoteSnapshotError.tooLarge(
                "\(chunkBytes) chunk bytes is over the \(limits.chunkBytes) byte limit")
        }
        // Sixteen characters from every helper there has been, and compared
        // on the main actor with the last snapshot's.
        guard snapshot.stream.utf8.count <= 128 else {
            throw RemoteSnapshotError.tooLarge("a stream name of \(snapshot.stream.utf8.count) bytes is no helper's")
        }
        return snapshot
    }

    /// The agents that the owners of the homes listed here run, which leaves
    /// out everyone else's on a host watched as the login user alone. By the
    /// names' bytes, as `isRun` tells accounts apart, and only names an
    /// account could have (RemoteHome.maxOwnerBytes): Settings asks each time
    /// a host is drawn, and to look up a long enough one stopped the app.
    var agentsOfHomeOwners: [RemoteProcessRecord] {
        func name(_ user: String) -> [UInt8]? {
            user.utf8.count <= RemoteHome.maxOwnerBytes ? Array(user.utf8) : nil
        }
        let owners = Set(homes.compactMap { name($0.user) })
        return processes.filter { name($0.user).map(owners.contains) ?? false }
    }
}

extension RemoteSnapshot {
    /// The pids of the agents whose pane another agent is in as well.
    ///
    /// What is typed into a pane goes to whichever of them reads it: the one
    /// started after another was suspended, or either of two when one
    /// started the other. The helper sends nothing then, whichever the keys
    /// are for (target_still_there), so a row of either offers none. The
    /// same exception holds as there: a launcher goes by its tool's name, and
    /// so do an agent's own workers, and each of those is one agent with the
    /// one above it. That one of a name started another is all a snapshot can
    /// tell of it. The helper asks for more, and may still refuse.
    ///
    /// A process no key could reach, a server above all, names no pane.
    static func agentsSharingAPane(_ processes: [RemoteProcessRecord]) -> Set<Int> {
        let inPanes = Dictionary(
            processes.filter { $0.pane != nil }.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        /// The topmost process of the agent this one belongs to. Whoever
        /// runs these names them, so a chain is followed no further than
        /// the helper follows one.
        func top(of process: RemoteProcessRecord) -> Int {
            var top = process
            for _ in 0..<32 {
                guard let above = top.agentAbove.flatMap({ inPanes[$0] }),
                      above.comm == top.comm, above.pane == top.pane
                else { break }
                top = above
            }
            return top.pid
        }
        var agents: [RemotePane?: Set<Int>] = [:]
        for process in inPanes.values { agents[process.pane, default: []].insert(top(of: process)) }
        return Set(inPanes.values.filter { (agents[$0.pane]?.count ?? 0) > 1 }.map(\.pid))
    }
}

enum RemoteSnapshotError: Error, CustomStringConvertible {
    case tooLarge(String)

    var description: String {
        switch self {
        case .tooLarge(let detail): "snapshot too large: \(detail)"
        }
    }
}
