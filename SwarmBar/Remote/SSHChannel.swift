import Foundation
import Synchronization

enum RemoteReachability: Equatable, Sendable {
    case connecting
    case reachable
    case unreachable(String)
    /// The host answers but cannot be watched until something is set up on
    /// it, such as a helper that sudo will no longer run without a password.
    /// Kept apart from `.unreachable` so the row can say what to do rather
    /// than only that something is wrong.
    case needsSetup(String)
}

enum SSHChannelError: Error, Equatable {
    case notRunning
    case closed(String)
    case badResponse(String)
    case timedOut
}

/// A line the helper pushed on its own rather than in answer to a request.
/// The payload is the whole line, so a caller decodes whatever fields its
/// event carries without this type having to know them.
///
/// `generation` is the helper process that said it, 0 where unknown.
/// Anything an event refers to, a held request above all, lives only as
/// long as that process, so a reader that saw `helperExited` for a
/// generation knows every later event from it is stale.
struct HelperEvent: Sendable {
    let name: String
    let payload: Data
    var generation: Int = 0
    /// Holds this event's place in its channel's EventBudget for as long as
    /// the event exists, queued or being handled. Nil for an event the
    /// channel made itself, or one a test built.
    var ticket: EventTicket? = nil

    /// Pushed by the channel itself, never by a helper, when a helper
    /// process is torn down for any reason. The name cannot collide with a
    /// helper event, which never starts with an underscore.
    static let helperExited = "_helper_exited"
    /// A held request is over: answered, given up on, or let go.
    static let holdEnded = "hook_resolved"
}

/// Ceilings on the events one channel may be holding for its reader. An
/// event line leaves the StdoutBudget once it is queued here, so without
/// these the helper would decide how much memory the Mac spends queueing
/// what it pushes faster than the relay takes it.
///
/// Each home has a share of its own, because one helper speaks for every
/// home on its host and any of their owners can send events as fast as they
/// like. With one ceiling for all of them, a single account could reach it
/// and take the helper away from everyone else, held requests and all.
struct EventLimits: Sendable {
    /// One event line. The helper answers a hook body over 256 KB with {}
    /// and never forwards it, and JSON escaping at most sextuples a byte,
    /// so an honest event stays well under this.
    let lineBytes: Int
    /// Events queued or being handled at once.
    let queuedEvents: Int
    /// Their lines' bytes, summed.
    let queuedBytes: Int
    /// The most of each that one home's events may be.
    let homeEvents: Int
    let homeBytes: Int

    /// A home's share is the whole unless it is given one.
    init(lineBytes: Int, queuedEvents: Int, queuedBytes: Int, homeEvents: Int? = nil, homeBytes: Int? = nil) {
        self.lineBytes = lineBytes
        self.queuedEvents = queuedEvents
        self.queuedBytes = queuedBytes
        self.homeEvents = homeEvents ?? queuedEvents
        self.homeBytes = homeBytes ?? queuedBytes
    }

    /// Eight homes' worth in all. A home's share takes the most its helper
    /// lets it send at once twice over (HOME_EVENT_BURST in
    /// swarmbar-helper.py), and its longest line.
    static let standard = EventLimits(
        lineBytes: 4 * 1024 * 1024,
        queuedEvents: 8 * 1024,
        queuedBytes: 32 * 1024 * 1024,
        homeEvents: 1024,
        homeBytes: 4 * 1024 * 1024)
}

/// What a channel's events are holding, for each home and in all, counted
/// when the reader queues one and released when the event is gone (see
/// EventTicket).
final class EventBudget: Sendable {
    private struct Share {
        var events = 0
        var bytes = 0
    }
    private struct State {
        var all = Share()
        /// Homes with something held. Nil is what names no home.
        var homes: [String?: Share] = [:]
    }

    let limits: EventLimits
    private let state = Mutex(State())

    init(limits: EventLimits) {
        self.limits = limits
    }

    /// Whether one more event of `bytes` fits its home's own share.
    func hasRoom(_ bytes: Int, home: String?) -> Bool {
        state.withLock { hasRoom(bytes, home: home, $0) }
    }

    /// True, and counted, when one more event of `bytes` fits its home's
    /// share and the whole.
    func admit(_ bytes: Int, home: String? = nil) -> Bool {
        state.withLock { state in
            guard hasRoom(bytes, home: home, state),
                  state.all.events < limits.queuedEvents,
                  state.all.bytes + bytes <= limits.queuedBytes
            else { return false }
            count(bytes, home: home, &state)
            return true
        }
    }

    /// Counts an event that has a place whatever else is held.
    func charge(_ bytes: Int, home: String?) {
        state.withLock { count(bytes, home: home, &$0) }
    }

    func release(_ bytes: Int, home: String? = nil) {
        state.withLock { state in
            state.all.events = max(0, state.all.events - 1)
            state.all.bytes = max(0, state.all.bytes - bytes)
            guard var share = state.homes[home] else { return }
            share.events -= 1
            share.bytes -= bytes
            state.homes[home] = share.events > 0 ? share : nil
        }
    }

    var held: (events: Int, bytes: Int) {
        state.withLock { ($0.all.events, $0.all.bytes) }
    }

    private func hasRoom(_ bytes: Int, home: String?, _ state: borrowing State) -> Bool {
        let share = state.homes[home] ?? Share()
        return bytes <= limits.lineBytes && share.events < limits.homeEvents
            && share.bytes + bytes <= limits.homeBytes
    }

    private func count(_ bytes: Int, home: String?, _ state: inout State) {
        state.all.events += 1
        state.all.bytes += bytes
        state.homes[home, default: Share()].events += 1
        state.homes[home, default: Share()].bytes += bytes
    }
}

/// One admitted event's share of its budget, given back when the last copy
/// of the event is released: when the queue drops it, or when its reader
/// has handled it and let it go. Tying the count to the event's own life
/// means nothing has to remember to release it.
final class EventTicket: Sendable {
    private let budget: EventBudget
    private let bytes: Int
    private let home: String?

    init(budget: EventBudget, bytes: Int, home: String? = nil) {
        self.budget = budget
        self.bytes = bytes
        self.home = home
    }

    deinit {
        budget.release(bytes, home: home)
    }
}

/// The events of one channel on their way to the relay, across every helper
/// process it runs. Each home's stay in the order they came, and the homes
/// take turns by the time their events take. The relay reads the sending
/// home's state for each one, in files that home sizes, so in a single line
/// a few hundred slow ones kept every other home's held request from the
/// screen for minutes, and even turn by turn a home of slow events held a
/// busy one to a few a second.
final class EventQueue: Sendable {
    /// What the queue has to know of an event line, read off it by the
    /// channel's reader. A home or an id longer than any real one is none at
    /// all, since the queue remembers both.
    struct Arrival: Sendable {
        let name: String
        let home: String?
        let rid: String?
        let held: Bool

        init(name: String, home: String? = nil, rid: String? = nil, held: Bool = false) {
            self.name = name
            self.home = home.flatMap { $0.utf8.count <= RemoteMirror.maxRemotePathBytes ? $0 : nil }
            self.rid = rid.flatMap { $0.utf8.count <= EventQueue.maxRequestIDBytes ? $0 : nil }
            self.held = held
        }
    }

    enum Outcome: Equatable {
        case queued
        /// Its home already has as much as one home may, so that home goes
        /// without it and no other does. `letGo` is the held request the
        /// helper is now waiting on for nothing, which has to be answered
        /// {} or its agent waits out the hold.
        case dropped(letGo: String?)
        /// Nothing the relay has to hear: its process is gone, or it ends a
        /// request that was let go.
        case ignored
        /// About nothing: the end of a request nobody asked, or one held for
        /// an answer that could never name it. No helper sends either.
        case empty
        /// Past what the queue holds, and no one home's doing.
        case overflowed
    }

    /// The helper's own are 32 characters, and it relays none over 64.
    static let maxRequestIDBytes = 128
    /// Held requests remembered for one home, twice what a helper holds for
    /// it at once. Past that the oldest are ones whose end was lost.
    static let maxAskingPerHome = 64
    /// And for all of them together, which is more homes with a full set
    /// waiting than any host has. Each keeps a place for its end, so this
    /// and the size of one bound what can be queued past the limits.
    static let maxAsking = 2048
    /// The line that ends one holds its id and its home's path.
    static let maxHoldEndBytes = 16 * 1024
    /// The most one event is counted as taking. The relay can be kept from
    /// one by something else entirely, and no home should be put behind the
    /// rest for longer than this for it.
    static let maxEventCost = Duration.seconds(1)
    /// Homes with nothing queued whose last events are still remembered,
    /// past as many again as have something. More than any host has.
    static let maxIdleHomes = 1024

    let budget: EventBudget

    private struct State {
        /// The newest helper process to have gone, while the relay has yet
        /// to hear of it.
        var exited: HelperEvent?
        var exitedGeneration = 0
        /// Queued events by home, oldest first, and the homes that have
        /// any, in the order they last came or were served.
        var lines: [String?: [HelperEvent]] = [:]
        var turns: [String?] = []
        /// The time each home's events have taken, and where the home served
        /// last stood. One with something new to say starts no further back
        /// than that, so none is owed for having been quiet, and what its
        /// last event took is remembered while it has nothing queued, so
        /// sending one at a time is no way around paying for them.
        var spent: [String?: Duration] = [:]
        var reached = Duration.zero
        /// Whose event the relay is on, and since when.
        var serving: (home: String?, since: SuspendingClock.Instant)?
        /// Held requests not yet over, by home, oldest first.
        var asking: [String: [Asked]] = [:]
        var finished = false

        struct Asked {
            let rid: String
            /// Whether the relay was given it. One that was let go instead
            /// is over soon after, and its end is news to nobody.
            var given: Bool
        }

        mutating func append(_ event: HelperEvent, home: String?) {
            if lines[home] == nil {
                turns.append(home)
                spent[home] = max(spent[home] ?? .zero, reached)
                if spent.count > 2 * lines.count + EventQueue.maxIdleHomes {
                    spent = spent.filter { lines[$0.key] != nil || $0.key == home }
                }
            }
            lines[home, default: []].append(event)
        }

        /// The relay is back for another event at `now`, done with the last.
        mutating func next(at now: SuspendingClock.Instant) -> HelperEvent? {
            if let serving {
                spent[serving.home, default: reached] += min(
                    serving.since.duration(to: now), EventQueue.maxEventCost)
                self.serving = nil
            }
            if let exited {
                self.exited = nil
                return exited
            }
            // The first of those that have had the least, so homes whose
            // events take the same go round in order.
            let costs = turns.map { spent[$0] ?? .zero }
            guard let turn = costs.indices.min(by: { costs[$0] < costs[$1] }) else { return nil }
            let home = turns.remove(at: turn)
            guard var line = lines.removeValue(forKey: home), !line.isEmpty else { return nil }
            let event = line.removeFirst()
            if !line.isEmpty {
                lines[home] = line
                turns.append(home)
            }
            reached = costs[turn]
            serving = (home, now)
            return event
        }

        /// Remembers a held request. False when there are too many in all
        /// for this to be a real host.
        mutating func ask(_ rid: String, home: String, given: Bool) -> Bool {
            var requests = asking[home] ?? []
            if let known = requests.firstIndex(where: { $0.rid == rid }) {
                requests[known].given = given || requests[known].given
            } else {
                if requests.count >= EventQueue.maxAskingPerHome {
                    // One that was let go before any a row may still show.
                    requests.remove(at: requests.firstIndex { !$0.given } ?? 0)
                } else if asking.values.reduce(0, { $0 + $1.count }) >= EventQueue.maxAsking {
                    return false
                }
                requests.append(Asked(rid: rid, given: given))
            }
            asking[home] = requests
            return true
        }

        /// Forgets a held request that is over, and says whose it was and
        /// whether the relay was given it. The home a helper names is only
        /// where to look first: an older helper names none.
        mutating func settle(_ rid: String, named: String?) -> (home: String, given: Bool)? {
            func asked(_ home: String) -> Asked? { asking[home]?.first { $0.rid == rid } }
            guard let home = named.flatMap({ asked($0) == nil ? nil : $0 })
                    ?? asking.keys.first(where: { asked($0) != nil }),
                  let request = asked(home)
            else { return nil }
            let rest = asking[home]?.filter { $0.rid != rid } ?? []
            asking[home] = rest.isEmpty ? nil : rest
            return (home, request.given)
        }
    }
    private let state = Mutex(State())
    /// Rung when there is something to take. One ring is kept while nobody
    /// is waiting, so none is ever missed.
    private let bell: AsyncStream<Void>
    private let ring: AsyncStream<Void>.Continuation

    /// Stands still while the Mac sleeps, so no home is charged a night.
    private let now: @Sendable () -> SuspendingClock.Instant

    init(limits: EventLimits, now: @escaping @Sendable () -> SuspendingClock.Instant = { .now }) {
        self.now = now
        budget = EventBudget(limits: limits)
        (bell, ring) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Takes one event line from a helper process.
    func offer(_ line: Data, _ arrival: Arrival, generation: Int) -> Outcome {
        let outcome = state.withLock { state -> Outcome in
            // Its process has gone since, and whatever it held with it.
            guard generation > state.exitedGeneration else { return .ignored }
            let home: String?
            if arrival.name == HelperEvent.holdEnded {
                // Never refused: the row would go on offering Approve for a
                // request that is over. It costs a flood nothing it had not
                // paid for, since there is one for each held request the
                // relay was given. For any other there is nothing to end.
                guard let rid = arrival.rid, let asked = state.settle(rid, named: arrival.home) else {
                    return .empty
                }
                guard asked.given else { return .ignored }
                guard line.count <= Self.maxHoldEndBytes else { return .overflowed }
                home = asked.home
                budget.charge(line.count, home: home)
            } else {
                home = arrival.home
                if arrival.held, arrival.rid == nil { return .empty }
                guard budget.hasRoom(line.count, home: home) else {
                    guard let home else { return .overflowed }
                    guard arrival.held, let rid = arrival.rid else { return .dropped(letGo: nil) }
                    _ = state.ask(rid, home: home, given: false)
                    return .dropped(letGo: rid)
                }
                if arrival.held, let rid = arrival.rid, let home, !state.ask(rid, home: home, given: true) {
                    return .overflowed
                }
                guard budget.admit(line.count, home: home) else { return .overflowed }
            }
            state.append(HelperEvent(
                name: arrival.name, payload: line, generation: generation,
                ticket: EventTicket(budget: budget, bytes: line.count, home: home)), home: home)
            return .queued
        }
        if outcome == .queued { ring.yield() }
        return outcome
    }

    /// A helper process has gone, and everything it was holding with it. The
    /// relay hears that next, ahead of whatever is queued, so no row goes on
    /// offering an answer to it. What it had queued goes: the relay takes no
    /// event from a process it knows is gone, and would otherwise read the
    /// mirror for each one first.
    func helperExited(generation: Int) {
        state.withLock { state in
            state.exitedGeneration = max(state.exitedGeneration, generation)
            state.exited = HelperEvent(
                name: HelperEvent.helperExited, payload: Data(), generation: state.exitedGeneration)
            state.lines = [:]
            state.turns = []
            state.spent = [:]
            state.reached = .zero
            state.serving = nil
            state.asking = [:]
        }
        ring.yield()
    }

    /// No more events will come. What is queued is still handed over.
    func finish() {
        state.withLock { $0.finished = true }
        ring.finish()
    }

    /// The next event, waiting for one. Nil once there will be no more, or
    /// when the task asking is cancelled.
    func next() async -> HelperEvent? {
        while true {
            let time = now()
            let (event, finished) = state.withLock { ($0.next(at: time), $0.finished) }
            if let event { return event }
            if finished { return nil }
            var rings = bell.makeAsyncIterator()
            guard await rings.next() != nil else {
                // Finished, perhaps with an event queued since the look above.
                return Task.isCancelled ? nil : state.withLock { $0.next(at: time) }
            }
        }
    }
}

/// How much more of something one helper process may send before it is taken
/// for broken. What is spent comes back over time, so a process that runs for
/// weeks is judged by how fast it sends a thing and not by how long it has
/// been up.
struct Allowance {
    let most: Double
    let perSecond: Double
    private var left: Double
    private var filled: SuspendingClock.Instant?

    init(most: Double, perSecond: Double) {
        self.most = most
        self.perSecond = perSecond
        left = most
    }

    /// False once `amount` is more than what is left.
    mutating func take(_ amount: Double, at now: SuspendingClock.Instant) -> Bool {
        if let filled {
            left = min(most, left + perSecond * max(0, filled.duration(to: now) / .seconds(1)))
        }
        filled = now
        guard left >= amount else { return false }
        left -= amount
        return true
    }
}

/// Splits a helper's output into lines as it arrives. Every byte is looked
/// at and copied a fixed number of times, however short the lines are: the
/// search for a newline goes on from where the last one stopped, and lines
/// already taken are dropped once a chunk is used up. Dropping them one by
/// one copied the rest of the chunk for each, so 64 KB of blank lines cost
/// two gigabytes of copying, and the host chooses the lines.
struct LineSplitter {
    private static let newline = Int32(UInt8(ascii: "\n"))

    private var bytes = Data()
    /// Where the next line starts.
    private var start = 0
    /// How far its newline has been looked for.
    private var searched = 0
    /// Bytes searched and copied so far, for tests that pin the cost as
    /// linear.
    private(set) var touchedBytes = 0

    mutating func append(_ chunk: Data) {
        bytes.append(chunk)
        touchedBytes += chunk.count
    }

    /// The next complete line, without its newline. Nil when no complete
    /// line has arrived yet, so a partial read is held rather than parsed
    /// as truncated JSON.
    mutating func next() -> Data? {
        let from = searched
        let found = bytes.withUnsafeBytes { raw -> Int? in
            guard from < raw.count, let base = raw.baseAddress,
                  let hit = memchr(base + from, Self.newline, raw.count - from)
            else { return nil }
            return base.distance(to: hit)
        }
        guard let end = found else {
            touchedBytes += bytes.count - from
            // The rest, all of it searched, in storage of its own size, so
            // that what a large reply took is given back at once and not
            // when the helper next speaks.
            if start > 0 {
                bytes = Data(bytes[start...])
                touchedBytes += bytes.count
                start = 0
            }
            searched = bytes.count
            return nil
        }
        // A copy, not a slice: a slice would keep the whole chunk in memory
        // for as long as the shortest event cut from it is queued.
        let line = Data(bytes[start..<end])
        touchedBytes += end + 1 - from + line.count
        start = end + 1
        searched = start
        return line
    }
}

/// The tail end of a helper's stderr, drained as it arrives. Draining keeps
/// a long-lived ssh from stalling once the pipe's buffer fills, and the
/// last line is the one worth showing: ssh's final word before it gives up
/// is what separates a missing NOPASSWD rule from an unauthorized key from
/// a host that is simply down.
///
/// Only the end is kept, and no line is looked at until one is asked for.
/// Nothing cuts stderr off, and reading each line as it came let a host keep
/// a core busy with a few megabytes a second of short ones.
final class StderrTail: Sendable {
    /// More than any one thing ssh has to say.
    private static let limit = 4096

    private struct State {
        var kept = Data()
        var finished = false
    }

    private let state = Mutex(State())

    func append(_ chunk: Data) {
        state.withLock { state in
            state.kept.append(chunk.suffix(Self.limit))
            if state.kept.count > Self.limit {
                state.kept = Data(state.kept.suffix(Self.limit))
            }
        }
    }

    func finish() {
        state.withLock { $0.finished = true }
    }

    /// The last non-empty line, at most 200 characters. An unterminated
    /// line counts, since it is the newest thing said.
    var hint: String {
        let kept = state.withLock { $0.kept }
        for line in kept.split(separator: UInt8(ascii: "\n")).reversed() {
            let text = SSHChannel.firstLine(of: Data(line))
            if !text.isEmpty { return text }
        }
        return ""
    }

    /// How much of it is held.
    var keptBytes: Int { state.withLock { $0.kept.count } }

    /// stdout and stderr close together when a process exits, but nothing
    /// orders their handlers, so the stdout side waits briefly for stderr
    /// to catch up before reading the hint.
    func waitForEnd(limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !state.withLock({ $0.finished }) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// The most stdout one host's helpers may have waiting on this Mac, shared
/// by every process its channel runs. Each process used to have a limit of
/// its own, and what a torn-down one had queued stayed until its reader had
/// worked through it, so a host that flooded, was cut off and was started
/// again added another 256 MB and another busy reader every time.
final class StdoutAllowance: Sendable {
    private struct State {
        var held = 0
        var readers = 0
    }

    let limit: Int
    private let state = Mutex(State())

    init(limit: Int) {
        self.limit = limit
    }

    /// Bytes waiting now, from every process together.
    var held: Int { state.withLock { $0.held } }
    /// Processes whose reader has not finished, the running one included.
    var readers: Int { state.withLock { $0.readers } }

    fileprivate func open() {
        state.withLock { $0.readers += 1 }
    }

    fileprivate func close() {
        state.withLock { $0.readers -= 1 }
    }

    fileprivate func take(_ count: Int) -> Bool {
        state.withLock { state in
            guard state.held + count <= limit else { return false }
            state.held += count
            return true
        }
    }

    fileprivate func giveBack(_ count: Int) {
        state.withLock { $0.held -= count }
    }
}

/// One helper process's part of its host's allowance: the stdout bytes that
/// have arrived and that its reader has not finished with, which is the
/// chunks queued between the pipe's handler and the reader, the reader's
/// unfinished line and the line it is on. The handler admits each chunk and
/// the reader releases each line, so a helper that streams without a
/// newline, or faster than the reader keeps up, cannot make the Mac hold
/// more than the limit however long it runs, with or without a request
/// waiting. Once over, it stays over: the stream is cut and the process
/// goes.
///
/// The reader ends it when it stops, whatever stopped it, and only then is
/// the rest given back: until the reader lets go, those bytes are in memory
/// and the next process must not be handed them a second time.
final class StdoutBudget: Sendable {
    private struct State {
        var held = 0
        var exceeded = false
        var ended = false
    }

    private let allowance: StdoutAllowance
    private let state = Mutex(State())

    init(_ allowance: StdoutAllowance) {
        self.allowance = allowance
        allowance.open()
    }

    /// True when `count` more bytes fit. False, and latched, otherwise, and
    /// false once the reader is gone.
    func admit(_ count: Int) -> Bool {
        state.withLock { state in
            guard !state.exceeded, !state.ended else { return false }
            guard allowance.take(count) else {
                state.exceeded = true
                return false
            }
            state.held += count
            return true
        }
    }

    func release(_ count: Int) {
        state.withLock { state in
            let given = min(count, state.held)
            state.held -= given
            allowance.giveBack(given)
        }
    }

    /// The reader has stopped, and whatever it had not read went with it.
    func end() {
        state.withLock { state in
            guard !state.ended else { return }
            state.ended = true
            allowance.giveBack(state.held)
            state.held = 0
            allowance.close()
        }
    }

    var exceeded: Bool {
        state.withLock { $0.exceeded }
    }
}

/// One long-lived helper process per host, with the helper as the remote
/// command. No listening ports anywhere: the ssh connection is the
/// authentication, which removes the token, the port collision and the
/// bastion problem at once.
///
/// Full duplex. Every request carries an id the helper echoes, so any number
/// of requests can be in flight at once and each answer finds its own
/// caller. A single reader per process owns stdout, splits it into lines and
/// routes them: a line with an id resumes the request waiting on it, and a
/// line with an event and no id goes to `events`.
actor SSHChannel {
    /// Readable from outside so the installer can tell a local helper,
    /// which is never pushed over ssh, from a remote one.
    nonisolated let launch: HelperLaunch
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    /// ssh's own stderr. Without it a missing NOPASSWD rule, an unauthorized
    /// key, a host key mismatch, a missing python3, a helper syntax error and
    /// a genuinely down host all collapse into the same "connection closed"
    /// and the row just says the host cannot be reached.
    private var errorOutput: FileHandle?
    private var stderrTail: StderrTail?
    /// Writes happen here, in order, rather than on the actor. A request
    /// that carries a large payload into a helper too busy to read it would
    /// otherwise block the actor, and every other request with it, until
    /// the pipe drained.
    private nonisolated let writer = DispatchQueue(label: "app.swarmbar.SSHChannel.writer")
    /// Feeds the current process's reader.
    private var chunkSink: AsyncStream<Data>.Continuation?
    /// The current process's reader. Finishing its stream does not stop it:
    /// a finished stream still hands over everything it had queued, which
    /// kept a torn-down process's reader busy for as long as its backlog
    /// lasted. Cancelling it does, at the next line.
    private var reader: Task<Void, Never>?
    private var failures = 0
    private var nextID = 1
    /// Every request still waiting on its answer. Each entry is removed
    /// before it is resumed, and only on this actor, so a response, a
    /// timeout, a process exit and a shutdown can race freely: whichever
    /// arrives first takes the continuation and the rest find nothing.
    private var pending: [Int: CheckedContinuation<Reply, Error>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]
    /// Requests whose caller was cancelled before the answer came. The
    /// helper answers them all the same, so these answers are expected and
    /// any other that finds nobody waiting is a stray line.
    private var abandoned: Set<Int> = []

    /// Counts helper processes started. Anything a caller learned from the
    /// helper belongs to the process that said it, so a caller that sees
    /// this change knows the helper restarted underneath it.
    private(set) var generation = 0
    private(set) var reachability: RemoteReachability = .connecting

    /// Events from every process this channel runs, across restarts, for
    /// the channel's whole life.
    nonisolated let events: AsyncStream<HelperEvent>
    private nonisolated let eventQueue: EventQueue

    /// The most stdout a helper may have in flight without ending a line.
    /// The reply line is the largest thing an honest helper sends, so this
    /// is the snapshot's own line ceiling.
    static let defaultStdoutLimit = RemoteSnapshot.Limits.standard.lineBytes
    /// Shared by every process this channel runs, so that starting another
    /// helper never adds to what the last one still holds.
    nonisolated let stdoutAllowance: StdoutAllowance
    /// Lines one process may send that answer no request and announce no
    /// event before it is taken for broken. Not zero, because a login shell
    /// may print a greeting ahead of the helper's first line, and far past
    /// any greeting: each such line costs a parse, and a helper sends none.
    static let maxStrayLines = 100
    /// How many of them are written to the log, per process.
    static let loggedStrayLines = 4
    /// Events one process may send that come to nothing: one Swift cannot
    /// read, or one about nothing (EventQueue.Outcome.empty). A helper sends
    /// none, and without a limit a host could keep a core busy reading them.
    /// But they are not stray lines, and the limit is far higher and comes
    /// back: an older helper passes on what any user of its host wrote, some
    /// seven thousand a second at most, and must not be taken from everyone
    /// else there for it. A long one counts as many, since reading it costs
    /// as much.
    static let maxEmptyEvents = 40_000.0
    static let emptyEventsPerSecond = 10_000.0
    static let emptyEventBytes = 4_096.0
    private nonisolated let log: @Sendable (String) -> Void
    /// Shared by every process this channel runs, since `events` outlives
    /// each one and an event being handled is still held when its helper
    /// has gone.
    nonisolated var eventBudget: EventBudget { eventQueue.budget }
    /// Held requests being let go because nobody will see them.
    private var lettingGo = 0
    /// The most of those at once. A helper holds 32 for a home, so this is
    /// eight homes flooding together, and it is what keeps a host that sends
    /// held requests without end from having the Mac answer without end.
    static let maxLettingGo = 256

    /// `log` is for tests, which count what a helper can make it write.
    init(
        launch: HelperLaunch, stdoutLimit: Int = SSHChannel.defaultStdoutLimit,
        eventLimits: EventLimits = .standard,
        log: @escaping @Sendable (String) -> Void = SwarmLog.log
    ) {
        self.launch = launch
        self.stdoutAllowance = StdoutAllowance(limit: stdoutLimit)
        self.log = log
        let queue = EventQueue(limits: eventLimits)
        eventQueue = queue
        events = AsyncStream { await queue.next() }
    }

    deinit {
        eventQueue.finish()
        chunkSink?.finish()
        reader?.cancel()
        process?.terminate()
    }

    nonisolated static func backoffSeconds(afterFailures failures: Int) -> Int {
        min(60, 1 << min(max(failures, 0), 6))
    }

    /// What the pipe's handler does with the bytes of one read. Past the
    /// ceiling it says so itself, there and then: the reader may have the
    /// whole backlog to go through before it could. False once nothing more
    /// is to be read.
    nonisolated static func receive(
        _ chunk: Data, into sink: AsyncStream<Data>.Continuation, budget: StdoutBudget,
        overCeiling: () -> Void
    ) -> Bool {
        if budget.admit(chunk.count) {
            sink.yield(chunk)
            return true
        }
        sink.finish()
        overCeiling()
        return false
    }

    /// The most values one line may hold. Decoding JSON keeps a few words
    /// for each of them, so a line's cost follows its values rather than its
    /// length, and 256 MB of short numbers, inside every limit on bytes,
    /// took gigabytes to read. The helper sends at most 131,072 records and
    /// a record is a dozen values, so an honest line has half this many.
    static let maxLineValues = 4 * 1024 * 1024

    /// Whether decoding a line would cost more than any helper's does.
    /// Counts what separates and opens values, and only between strings: a
    /// file's name and a process's arguments are any user's to choose on the
    /// host, and a name full of commas must not have everyone's snapshot
    /// refused.
    nonisolated static func holdsTooManyValues(_ line: Data, limit: Int = maxLineValues) -> Bool {
        // A value and what comes before it take two bytes at the least, so
        // most lines need no count.
        guard line.count / 2 > limit else { return false }
        return line.withUnsafeBytes { raw in
            var values = 0, inString = false, escaped = false
            for byte in raw {
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""):
                    inString = true
                case UInt8(ascii: ","), UInt8(ascii: ":"), UInt8(ascii: "["), UInt8(ascii: "{"):
                    values += 1
                    if values > limit { return true }
                default:
                    break
                }
            }
            return false
        }
    }

    /// Sends one command and waits for the line that answers it. The line
    /// comes back undecoded, whatever its `ok`, because only the caller
    /// knows the shape its command returns.
    ///
    /// A request past `timeout` throws `.timedOut` and kills the helper. A
    /// helper that has stopped answering cannot be trusted with the next
    /// request either, and a fresh process is one spawn away.
    func request(
        _ command: String, _ arguments: [String: JSONValue] = [:],
        timeout: Duration = .seconds(30)
    ) async throws -> Data {
        line(of: try await exchange(command, arguments, timeout: timeout))
    }

    /// The same about something that one helper process is holding, for that
    /// process alone. Throws `.notRunning` once it has gone.
    func request(
        _ command: String, _ arguments: [String: JSONValue],
        timeout: Duration = .seconds(30), only generation: Int
    ) async throws -> Data {
        line(of: try await exchange(command, arguments, timeout: timeout, only: generation))
    }

    private func line(of reply: Reply) -> Data {
        // Only `ok: true` is an answer worth the name. A helper that meets
        // every request with an error is alive but not working.
        if reply.ok { noteAnswered(generation: reply.generation) }
        return reply.line
    }

    /// `since` tells the helper that this Mac looks at what a file goes on
    /// from after snapshots that left it out (RemoteFileRecord.since). Not
    /// told so, it ships such a file whole.
    func snapshot() async throws -> RemoteSnapshot {
        let reply = try await exchange("snapshot", ["since": .bool(true)], timeout: .seconds(30))
        let decoded: RemoteSnapshot
        do {
            decoded = try RemoteSnapshot.decode(reply.line)
            guard decoded.ok else { throw SSHChannelError.badResponse("ok is false") }
        } catch {
            // A failed process is counted where it fails, once however many
            // requests were waiting on it, so callers must not also call
            // noteFailure for a request error or `failures` double-counts.
            // A reply that does not decode is the one failure only this
            // caller can see.
            let detail = (error as? RemoteSnapshotError)?.description
                ?? String(decoding: reply.line.prefix(200), as: UTF8.self)
            let failure = SSHChannelError.badResponse(detail)
            noteFailure(String(describing: failure))
            throw failure
        }
        noteAnswered(generation: reply.generation)
        return decoded
    }

    /// One answered request. `ok` is read by the reader, off the actor, so
    /// a large reply is not parsed a second time here.
    private struct Reply: Sendable {
        let line: Data
        let ok: Bool
        let generation: Int
    }

    /// Starts a helper when none is running, except for a request that is
    /// about something one process is holding and so names it with `only`.
    /// That one gets it or nobody does. A new one has never heard of the
    /// thing, and starting it would let a host that asks and then goes be
    /// started again as often as it asks, whatever wait its failures had
    /// come to.
    private func exchange(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration, only asking: Int? = nil
    ) async throws -> Reply {
        try Task.checkCancellation()
        if let asking {
            guard asking == generation, process?.isRunning == true else { throw SSHChannelError.notRunning }
        } else {
            do {
                try start()
            } catch {
                noteFailure(String(describing: error))
                throw error
            }
        }

        let id = nextID
        nextID += 1
        var fields = arguments
        fields["cmd"] = .string(command)
        fields["id"] = .int(id)
        let frame = try JSONEncoder().encode(JSONValue.object(fields)) + Data("\n".utf8)
        let generation = self.generation

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                timers[id] = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.expire(id, generation: generation)
                }
                send(frame, id: id, generation: generation)
            }
        } onCancel: {
            // A cancelled caller stops waiting, but the helper is fine and
            // the line it eventually sends is simply dropped as unclaimed.
            Task { await self.abandon(id) }
        }
    }

    private func abandon(_ id: Int) {
        guard pending[id] != nil else { return }
        abandoned.insert(id)
        settle(id, .failure(CancellationError()))
    }

    /// Requests written and not yet answered.
    var waitingRequests: Int { pending.count }

    /// The helper answered properly, so the host can be reached. That is
    /// all it proves, and it leaves the failures counted: every poll opens
    /// with a ping, and clearing them there made each snapshot the mirror
    /// refused the first failure all over again, so a host that never once
    /// completed a poll was asked for everything every two seconds. Ignored
    /// for a process that has since been torn down or replaced, whose
    /// answer says nothing about the one running now.
    private func noteAnswered(generation: Int) {
        guard generation == self.generation, process != nil else { return }
        reachability = .reachable
    }

    /// A whole poll went through: answered, applied to the mirror and synced
    /// to the rows. The one thing that ends a run of failures, so the next
    /// one starts from a short wait again and anything less keeps backing
    /// off toward the cap, where the reinstall is.
    func notePollCompleted() {
        failures = 0
    }

    /// Stops the helper on purpose. Every waiting request fails with
    /// `.closed`, and none of it counts as a failure, since nothing went
    /// wrong with the host.
    func shutdown() {
        tearDown(failing: .closed("channel shut down"))
    }

    /// Whatever a pipe already holds, without ever waiting for more.
    ///
    /// `availableData` is the obvious call and it is wrong here: it blocks
    /// until bytes or EOF, so a child that is alive and quiet hangs the
    /// caller, and when the spawn itself failed the parent still holds the
    /// write end so EOF never comes at all. Switching the descriptor to
    /// non-blocking for one read has neither problem.
    nonisolated static func readAvailable(_ handle: FileHandle, limit: Int = 4096) -> Data {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
            return Data()
        }
        defer { _ = fcntl(descriptor, F_SETFL, flags) }
        var buffer = [UInt8](repeating: 0, count: limit)
        let count = buffer.withUnsafeMutableBytes { raw in
            read(descriptor, raw.baseAddress, limit)
        }
        return count > 0 ? Data(buffer.prefix(count)) : Data()
    }

    /// The first non-empty line of a child's stderr, short enough to sit in
    /// an error payload. A diagnostic, not a dump: ssh is happy to print a
    /// dozen lines of host key warning and the row only has space to say
    /// which kind of failure this was.
    nonisolated static func firstLine(of data: Data, limit: Int = 200) -> String {
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(limit)) }
        }
        return ""
    }

    /// Counts one failure, marks the host unreachable and kills the helper,
    /// failing whatever was still waiting on it.
    func noteFailure(_ message: String) {
        failures += 1
        reachability = .unreachable(message)
        tearDown(failing: .closed(message))
    }

    var currentBackoff: Int { Self.backoffSeconds(afterFailures: failures) }

    private nonisolated var label: String {
        switch launch {
        case .ssh(let alias, _): alias
        case .local: "the local helper"
        }
    }

    private func start() throws {
        if let process, process.isRunning { return }
        if process != nil {
            // Exited, and its reader has not reported the EOF yet. Counted
            // here because that report will name an old generation and be
            // ignored.
            noteFailure(failureMessage("connection closed by \(label)"))
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: launch.executable)
        task.arguments = launch.arguments
        if let environment = launch.environment {
            task.environment = environment
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = stderr
        do {
            try task.run()
        } catch {
            throw SSHChannelError.closed(error.localizedDescription)
        }

        generation += 1
        let generation = self.generation

        // The handler runs on a dispatch queue Foundation owns, so the
        // blocking read never occupies the actor or a cooperative-pool
        // thread, and with a fleet of hosts each holding a quiet connection
        // open, parking one pool thread per host would starve the pool.
        // The stream keeps the chunks in order for the reader below.
        let tail = StderrTail()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                tail.finish()
            } else {
                tail.append(chunk)
            }
        }

        let (chunks, sink) = AsyncStream.makeStream(of: Data.self)
        let budget = StdoutBudget(stdoutAllowance)
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                // EOF. Left installed, the handler is called again and
                // again with nothing.
                handle.readabilityHandler = nil
                sink.finish()
                return
            }
            let more = Self.receive(chunk, into: sink, budget: budget) {
                Task { await self?.overflowed(generation: generation) }
            }
            if !more { handle.readabilityHandler = nil }
        }

        process = task
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        errorOutput = stderr.fileHandleForReading
        stderrTail = tail
        chunkSink = sink

        // Detached and holding the channel weakly, so the line parsing,
        // which for a snapshot is a megabyte of JSON, happens off the actor
        // and an abandoned channel is not kept alive by its own reader.
        reader = Task.detached { [weak self] in
            defer { budget.end() }
            var lines = LineSplitter()
            var heard = Heard(generation: generation)
            for await chunk in chunks {
                lines.append(chunk)
                // Asked before every line and not only between chunks: one
                // chunk can hold tens of thousands of lines, and the stream
                // hands over the rest of a torn-down process's chunks
                // whether anyone wants them or not.
                while !Task.isCancelled, let line = lines.next() {
                    guard let self, await self.route(line, &heard) else { return }
                    budget.release(line.count + 1)
                }
                if Task.isCancelled { return }
            }
            if Task.isCancelled { return }
            if budget.exceeded {
                await self?.overflowed(generation: generation)
                return
            }
            await tail.waitForEnd(limit: .milliseconds(250))
            await self?.readerEnded(generation: generation)
        }
    }

    /// What one process's reader has met so far.
    private struct Heard {
        let generation: Int
        var strays = 0
        var emptyEvents = Allowance(
            most: SSHChannel.maxEmptyEvents, perSecond: SSHChannel.emptyEventsPerSecond)
        /// Each is logged once.
        var droppedEvents = false
        var lostEvents = false
    }

    /// Sends one line where it belongs, off the actor. False when the
    /// process that sent it is finished with and its reader should stop.
    private nonisolated func route(_ line: Data, _ heard: inout Heard) async -> Bool {
        let generation = heard.generation
        switch Self.frame(of: line) {
        case .response(let id, let ok):
            if await deliver(Reply(line: line, ok: ok, generation: generation), id: id) { return true }
        case .event(let arrival):
            switch eventQueue.offer(line, arrival, generation: generation) {
            case .queued, .ignored:
                return true
            case .dropped(let request):
                if !heard.droppedEvents {
                    heard.droppedEvents = true
                    log("SwarmBar: \(label): events from \(DisplayText.line(arrival.home ?? "")) come faster "
                        + "than they are handled, so some are dropped")
                }
                // Not left to run out: the helper would hold its agent for
                // an answer no one here can be asked for.
                if let request { await letGo(request, generation: generation) }
                return true
            case .empty:
                return await toleratesEmptyEvent(of: line.count, &heard)
            case .overflowed:
                await eventsOverflowed(generation: generation)
                return false
            }
        case .unreadableEvent:
            if !heard.lostEvents {
                heard.lostEvents = true
                log("SwarmBar: \(label): an event could not be read and is left out")
            }
            return await toleratesEmptyEvent(of: line.count, &heard)
        case .tooDense:
            await overflowed(generation: generation)
            return false
        case .unrouted:
            break
        }
        // Nobody is waiting on it: an answer to nothing, a greeting the
        // login shell printed, a request the helper could not parse.
        heard.strays += 1
        if heard.strays <= Self.loggedStrayLines {
            log("SwarmBar: unrouted helper line: \(String(decoding: line.prefix(200), as: UTF8.self))")
        } else if heard.strays == Self.loggedStrayLines + 1 {
            log("SwarmBar: more unrouted helper lines, not logged")
        }
        guard heard.strays > Self.maxStrayLines else { return true }
        await sentStrayLines(generation: generation)
        return false
    }

    /// One more event that comes to nothing. False when that is one too many
    /// and the process has been torn down for it.
    private nonisolated func toleratesEmptyEvent(of bytes: Int, _ heard: inout Heard) async -> Bool {
        if heard.emptyEvents.take(1 + Double(bytes) / Self.emptyEventBytes, at: .now) { return true }
        await sentStrayLines(generation: heard.generation)
        return false
    }

    /// Answers a held request nobody here will see with {}, so its agent
    /// falls back to its own prompt now rather than when the hold runs out.
    private func letGo(_ rid: String, generation: Int) {
        guard lettingGo < Self.maxLettingGo else { return }
        lettingGo += 1
        Task {
            defer { lettingGo -= 1 }
            _ = try? await exchange(
                "hook_reply", ["rid": .string(rid), "body": .object([:])], timeout: .seconds(30), only: generation)
        }
    }

    /// The helper sent more than the ceiling without ending a line, or a
    /// line holding more than any helper has to say. Counted as a failure
    /// like any other broken helper, which tears the process down and backs
    /// off before the next one.
    private func overflowed(generation: Int) {
        guard generation == self.generation, process != nil else { return }
        noteFailure("\(label) sent more output than SwarmBar accepts")
    }

    /// The helper keeps sending lines that are neither an answer to a
    /// request nor an event, or events that come to nothing. Reading them
    /// costs time however short they are, so past a few of the one, and many
    /// more of the other, it is broken like one that never ends a line.
    private func sentStrayLines(generation: Int) {
        guard generation == self.generation, process != nil else { return }
        noteFailure("\(label) sent output SwarmBar can't read")
    }

    /// The helper pushed more events than the queue holds, and no one home
    /// is behind it, or an event for nobody past what one may be. The same
    /// failure as an endless line: the process goes and the next one waits
    /// out the backoff.
    private func eventsOverflowed(generation: Int) {
        guard generation == self.generation, process != nil else { return }
        noteFailure("\(label) sent events faster than SwarmBar handles them")
    }

    private enum Frame {
        case response(Int, ok: Bool)
        case event(EventQueue.Arrival)
        /// An event holding something Swift does not read.
        case unreadableEvent
        /// Costs more to decode than anything a helper sends.
        case tooDense
        case unrouted
    }

    /// How a helper writes the start of every event it pushes, and of
    /// nothing else.
    private static let eventOpening = Data(#"{"event": ""#.utf8)

    private struct Envelope: Decodable {
        let id: Int?
        let event: String?
        let ok: Bool?
        /// An event's, for the queue. One of another type is left out
        /// rather than costing the line, since a reply may use the name for
        /// something else.
        let home: String?
        let rid: String?
        let held: Bool?

        enum CodingKeys: CodingKey { case id, event, ok, home, rid, held }

        init(from decoder: Decoder) throws {
            let line = try decoder.container(keyedBy: CodingKeys.self)
            id = try line.decodeIfPresent(Int.self, forKey: .id)
            event = try line.decodeIfPresent(String.self, forKey: .event)
            ok = try line.decodeIfPresent(Bool.self, forKey: .ok)
            home = try? line.decodeIfPresent(String.self, forKey: .home)
            rid = try? line.decodeIfPresent(String.self, forKey: .rid)
            held = try? line.decodeIfPresent(Bool.self, forKey: .held)
        }
    }

    /// What an event carries is any user's to choose on the host, and an
    /// older helper forwards what python takes for JSON and Swift does not:
    /// NaN, or nesting past 512. Such a line is lost, but it says little
    /// against the helper, and counting it as noise would let one user have
    /// the helper taken from everyone else (maxEmptyEvents).
    private nonisolated static func frame(of line: Data) -> Frame {
        let isEvent = line.starts(with: eventOpening)
        guard !holdsTooManyValues(line) else { return isEvent ? .unreadableEvent : .tooDense }
        guard !line.isEmpty, let envelope = try? JSONDecoder().decode(Envelope.self, from: line) else {
            return isEvent ? .unreadableEvent : .unrouted
        }
        if let id = envelope.id { return .response(id, ok: envelope.ok == true) }
        if let event = envelope.event {
            return .event(.init(
                name: event, home: envelope.home, rid: envelope.rid, held: envelope.held == true))
        }
        return .unrouted
    }

    /// Hands an answer to whoever is waiting on it. Health is not judged
    /// here: carrying an id only proves the helper is alive, and the caller
    /// decides whether the answer was any good. False when nobody asked, or
    /// the request was answered already.
    private func deliver(_ reply: Reply, id: Int) -> Bool {
        // The process has gone since. Its reader is about to hear so.
        guard reply.generation == generation, process != nil else { return true }
        if pending[id] != nil {
            settle(id, .success(reply))
            return true
        }
        return abandoned.remove(id) != nil
    }

    /// stdout reached EOF, which means the process is gone or going.
    private func readerEnded(generation: Int) {
        guard generation == self.generation, process != nil else { return }
        noteFailure(failureMessage("connection closed by \(label)"))
    }

    private func expire(_ id: Int, generation: Int) {
        guard pending[id] != nil else { return }
        settle(id, .failure(SSHChannelError.timedOut))
        // Only the process the request was written to. If that one is
        // already gone and a fresh one is running, there is nothing to kill.
        guard generation == self.generation, process != nil else { return }
        noteFailure("\(label) stopped answering")
    }

    private func settle(_ id: Int, _ result: Result<Reply, Error>) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        timers.removeValue(forKey: id)?.cancel()
        continuation.resume(with: result)
    }

    private func tearDown(failing error: SSHChannelError) {
        if process != nil {
            // Whatever the helper was holding went with it, so a reader
            // must stop offering answers to it now, not when a hold window
            // runs out. Said here because every way a process ends, a
            // crash, a timeout or a shutdown, comes through here.
            eventQueue.helperExited(generation: generation)
        }
        output?.readabilityHandler = nil
        errorOutput?.readabilityHandler = nil
        chunkSink?.finish()
        reader?.cancel()
        try? input?.close()
        process?.terminate()
        process = nil
        input = nil
        output = nil
        errorOutput = nil
        stderrTail = nil
        chunkSink = nil
        reader = nil
        abandoned = []
        for id in Array(pending.keys) {
            settle(id, .failure(error))
        }
    }

    private func send(_ frame: Data, id: Int, generation: Int) {
        guard let input else {
            settle(id, .failure(SSHChannelError.notRunning))
            return
        }
        writer.async { [weak self] in
            do {
                try input.write(contentsOf: frame)
            } catch {
                let reason = error.localizedDescription
                Task { await self?.writeFailed(id, generation: generation, reason: reason) }
            }
        }
    }

    /// A write that fails means the pipe is gone, so the process is too.
    /// The request fails here even if the reader has not noticed the exit
    /// yet, and the process is counted once, by whichever path gets there
    /// first.
    private func writeFailed(_ id: Int, generation: Int, reason: String) {
        let message = failureMessage(reason)
        settle(id, .failure(SSHChannelError.closed(message)))
        guard generation == self.generation, process != nil else { return }
        noteFailure(message)
    }

    /// Appends whatever ssh said to a failure message, so the row's reason
    /// separates a missing NOPASSWD rule from an unauthorized key from a
    /// host key mismatch from a host that is simply down.
    private func failureMessage(_ reason: String) -> String {
        let hint = stderrTail?.hint ?? ""
        guard !hint.isEmpty else {
            log("SwarmBar: \(label) failed with no stderr: \(reason)")
            return reason
        }
        log("SwarmBar: \(label) ssh said: \(hint)")
        return "\(reason): \(hint)"
    }
}
