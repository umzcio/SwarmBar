import Foundation
import Synchronization
import Testing
@testable import SwarmBar

/// The line between a host's helper and the relay. One home's events may
/// cost that home alone: every rule here has another home, or the relay's
/// next event, on the other side of it.
///
/// A lost event would leave a test waiting for it, so each has a limit.
@Suite("Helper event queue", .timeLimit(.minutes(1)))
struct HelperEventQueueTests {
    private let limits = EventLimits(
        lineBytes: 1_000, queuedEvents: 40, queuedBytes: 20_000, homeEvents: 10, homeBytes: 5_000)

    /// A queue whose clock stands still, so that every event costs the same
    /// and homes go round in the order they came. Turns follow real time
    /// otherwise, and no test's order may depend on that.
    private func stillQueue() -> EventQueue {
        let now = SuspendingClock.now
        return EventQueue(limits: limits, now: { now })
    }

    private func hook(_ home: String?, rid: String? = nil, held: Bool = false) -> EventQueue.Arrival {
        .init(name: "hook", home: home, rid: rid, held: held)
    }

    private func end(_ rid: String, home: String? = nil) -> EventQueue.Arrival {
        .init(name: "hook_resolved", home: home, rid: rid)
    }

    /// A line that says which one it is, so what comes out can be told apart.
    private func line(_ label: String, bytes: Int = 0) -> Data {
        Data(label.utf8) + Data(count: max(0, bytes - label.utf8.count))
    }

    private func labels(_ queue: EventQueue, _ count: Int) async -> [String] {
        var taken: [String] = []
        for _ in 0..<count {
            guard let event = await queue.next() else { break }
            taken.append(event.payload.isEmpty ? event.name : String(decoding: event.payload, as: UTF8.self))
        }
        return taken
    }

    @Test("a home past its share loses its own events, and another home's come next")
    func aFloodingHomePaysAlone() async {
        let queue = stillQueue()
        for n in 0..<10 {
            #expect(queue.offer(line("a\(n)"), hook("/home/a", rid: "a\(n)"), generation: 1) == .queued)
        }
        for n in 10..<200 {
            #expect(queue.offer(line("a\(n)"), hook("/home/a", rid: "a\(n)"), generation: 1)
                == .dropped(letGo: nil))
        }
        // The helper is waiting on a held one, so it has to hear {}.
        #expect(queue.offer(line("ah"), hook("/home/a", rid: "ah", held: true), generation: 1)
            == .dropped(letGo: "ah"))

        #expect(queue.offer(line("b0"), hook("/home/b", rid: "b0", held: true), generation: 1) == .queued)
        #expect(await labels(queue, 11) == ["a0", "b0"] + (1..<10).map { "a\($0)" })
        // Handled, they leave the home its share again.
        #expect(queue.budget.held == (0, 0))
        #expect(queue.offer(line("a"), hook("/home/a"), generation: 1) == .queued)
    }

    /// A clock the test moves, for what handling an event took.
    private final class HandClock: Sendable {
        private let time = Mutex(SuspendingClock.now)
        var now: SuspendingClock.Instant { time.withLock { $0 } }
        func advance(_ duration: Duration) { time.withLock { $0 = $0.advanced(by: duration) } }
    }

    /// Takes events as the relay does, one after another, each costing what
    /// its home's do, until `home` has nothing left. Says how many of the
    /// other homes' were handled on the way.
    private func drain(
        _ queue: EventQueue, _ clock: HandClock, until home: String, count: Int, cost: (String) -> Duration,
        after: (String) -> Void = { _ in }
    ) async -> Int {
        var mine = 0, others = 0
        while mine < count, let event = await queue.next() {
            let from = String(decoding: event.payload, as: UTF8.self)
            clock.advance(cost(from))
            if from == home { mine += 1 } else { others += 1 }
            after(from)
        }
        return others
    }

    /// The relay reads the sending home's state for every event, in files
    /// the home sizes. Taking one from each in turn let a home of slow ones
    /// hold a busy, honest home to a few a second, so that its approvals
    /// waited behind its own status events and were at last dropped.
    @Test("homes take turns by the time their events cost, not by their number")
    func turnsFollowCost() async {
        let clock = HandClock()
        let queue = EventQueue(limits: .standard, now: { clock.now })
        for _ in 0..<200 {
            _ = queue.offer(line("/slow"), hook("/slow"), generation: 1)
            _ = queue.offer(line("/busy"), hook("/busy"), generation: 1)
        }
        let slow = await drain(queue, clock, until: "/busy", count: 200) {
            $0 == "/slow" ? .milliseconds(300) : .milliseconds(3)
        }
        // 600 ms of the busy home's, so about as much of the slow one's.
        #expect(slow <= 3, "\(slow) slow events ran first")
    }

    /// Having nothing queued at the moment is no way out of it: here the
    /// home comes back only once the relay has moved on to another's event.
    @Test("a home sending one slow event at a time still pays for the last")
    func aCostIsRemembered() async {
        let clock = HandClock()
        let queue = EventQueue(limits: .standard, now: { clock.now })
        let queued = Mutex(true)
        _ = queue.offer(line("/slow"), hook("/slow"), generation: 1)
        for _ in 0..<200 { _ = queue.offer(line("/busy"), hook("/busy"), generation: 1) }
        let slow = await drain(
            queue, clock, until: "/busy", count: 200,
            cost: { $0 == "/slow" ? .milliseconds(300) : .milliseconds(3) },
            after: { from in
                if from == "/slow" {
                    queued.withLock { $0 = false }
                } else if queued.withLock({ let was = $0; $0 = true; return !was }) {
                    _ = queue.offer(line("/slow"), hook("/slow"), generation: 1)
                }
            })
        #expect(slow >= 1 && slow <= 3, "\(slow) slow events ran first")
    }

    /// Nor does a quiet hour earn a home the right to go first for as long,
    /// or one event the Mac slept through put its home behind for good.
    @Test("a home is neither owed for being quiet nor in debt for more than one event")
    func creditAndDebtAreBounded() async {
        let clock = HandClock()
        let queue = EventQueue(limits: .standard, now: { clock.now })
        for _ in 0..<100 { _ = queue.offer(line("/old"), hook("/old"), generation: 1) }
        _ = await drain(queue, clock, until: "/old", count: 50, cost: { _ in .milliseconds(10) })
        for _ in 0..<100 { _ = queue.offer(line("/new"), hook("/new"), generation: 1) }
        let new = await drain(queue, clock, until: "/old", count: 20, cost: { _ in .milliseconds(10) })
        #expect(new >= 18 && new <= 22, "\(new) of the newcomer's for 20 of the other's")

        let after = EventQueue(limits: .standard, now: { clock.now })
        for _ in 0..<2_000 { _ = after.offer(line("/other"), hook("/other"), generation: 1) }
        _ = after.offer(line("/slept"), hook("/slept"), generation: 1)
        _ = after.offer(line("/slept"), hook("/slept"), generation: 1)
        let waited = await drain(
            after, clock, until: "/slept", count: 2, cost: { $0 == "/slept" ? .seconds(3600) : .milliseconds(10) })
        #expect(waited <= 1 + Int(EventQueue.maxEventCost / .milliseconds(10)), "waited behind \(waited)")
    }

    @Test("a home's share is bounded in bytes too, and one line past the ceiling costs its home only")
    func aHomePaysForItsBytes() {
        let queue = stillQueue()
        for _ in 0..<5 {
            #expect(queue.offer(line("a", bytes: 1_000), hook("/home/a"), generation: 1) == .queued)
        }
        #expect(queue.offer(line("a", bytes: 1), hook("/home/a"), generation: 1) == .dropped(letGo: nil))
        #expect(queue.offer(line("b", bytes: 1_001), hook("/home/b", rid: "r", held: true), generation: 1)
            == .dropped(letGo: "r"))
        #expect(queue.offer(line("b", bytes: 1_000), hook("/home/b"), generation: 1) == .queued)
        #expect(queue.budget.held == (6, 6_000))
    }

    /// Nothing the helper says puts these down to anyone, so past the share
    /// it is the helper that is broken.
    @Test("events naming no home share one place, and past it the queue overflows")
    func namelessEventsOverflow() {
        let queue = stillQueue()
        for _ in 0..<10 {
            #expect(queue.offer(line("x"), hook(nil), generation: 1) == .queued)
        }
        #expect(queue.offer(line("x"), hook(nil), generation: 1) == .overflowed)
        #expect(queue.offer(line("b"), hook("/home/b"), generation: 1) == .queued)
        #expect(stillQueue().offer(line("x", bytes: 1_001), hook(nil), generation: 1) == .overflowed)
        // A name no home could have is no name: the queue would keep it.
        let long = String(repeating: "x", count: RemoteMirror.maxRemotePathBytes + 1)
        #expect(queue.offer(line("x"), hook(long), generation: 1) == .overflowed)
    }

    @Test("more than the queue holds with every home inside its share overflows it")
    func manyHomesOverflow() {
        let queue = stillQueue()
        for n in 0..<40 {
            #expect(queue.offer(line("x"), hook("/home/\(n)"), generation: 1) == .queued)
        }
        #expect(queue.offer(line("x"), hook("/home/new"), generation: 1) == .overflowed)
        #expect(queue.budget.held.events == 40)
    }

    /// Losing it would leave a row offering Approve for a request that is
    /// over, so nothing its own home or any other has queued keeps it out.
    @Test("the end of a hold always gets through, behind its request")
    func theEndOfAHoldAlwaysFits() async {
        let queue = stillQueue()
        #expect(queue.offer(line("ask"), hook("/home/a", rid: "r1", held: true), generation: 1) == .queued)
        for home in ["/home/a", "/home/b", "/home/c", "/home/d"] {
            for _ in 0..<20 { _ = queue.offer(line("."), hook(home), generation: 1) }
        }
        #expect(queue.budget.held.events == 40)
        #expect(queue.offer(line("end"), end("r1", home: "/home/a"), generation: 1) == .queued)
        #expect(queue.budget.held.events == 41)
        let order = await labels(queue, 41)
        #expect(order.first == "ask")
        #expect(order.last == "end")
        #expect(queue.budget.held == (0, 0))
    }

    /// Helpers before this one left the home out of it.
    @Test("an end that names no home counts against the home that asked")
    func anUnnamedEndIsTheAskersOwn() async {
        let queue = stillQueue()
        _ = queue.offer(line("a ask"), hook("/home/a", rid: "ra", held: true), generation: 1)
        _ = queue.offer(line("b ask"), hook("/home/b", rid: "rb", held: true), generation: 1)
        _ = queue.offer(line("b more"), hook("/home/b"), generation: 1)
        #expect(queue.offer(line("b end"), end("rb"), generation: 1) == .queued)
        // Filed with b's own, so it stays behind all of them.
        #expect(await labels(queue, 4) == ["a ask", "b ask", "b more", "b end"])
    }

    @Test("an end to a request the relay was never told of says nothing and takes no room")
    func aStrayEndIsDropped() {
        let queue = stillQueue()
        for n in 0..<500 {
            #expect(queue.offer(line("."), end("r\(n)"), generation: 1) == .empty)
        }
        // One never held has no end either.
        _ = queue.offer(line("."), hook("/home/b", rid: "status", held: false), generation: 1)
        #expect(queue.offer(line("."), end("status", home: "/home/b"), generation: 1) == .empty)
        #expect(queue.budget.held.events == 1)
        // And each ends once.
        _ = queue.offer(line("."), hook("/home/b", rid: "r", held: true), generation: 1)
        #expect(queue.offer(line("."), end("r"), generation: 1) == .queued)
        #expect(queue.offer(line("."), end("r"), generation: 1) == .empty)
    }

    /// The helper hears {} for it and says that it is over, as it must. That
    /// is one line for each, which any user can cause by the thousand, so it
    /// must not pass for a helper talking about nothing.
    @Test("the end of a request that was let go is expected, and the relay is not told")
    func theEndOfADroppedRequestIsExpected() async {
        let queue = stillQueue()
        #expect(queue.offer(line("ask"), hook("/home/a", rid: "shown", held: true), generation: 1) == .queued)
        for _ in 0..<9 { _ = queue.offer(line("."), hook("/home/a"), generation: 1) }
        for n in 0..<(EventQueue.maxAskingPerHome * 3) {
            #expect(queue.offer(line("."), hook("/home/a", rid: "r\(n)", held: true), generation: 1)
                == .dropped(letGo: "r\(n)"))
            #expect(queue.offer(line("."), end("r\(n)", home: "/home/a"), generation: 1) == .ignored)
        }
        // Not even when their ends are slow to come do they push out one the
        // relay was given, whose row waits for its end.
        for n in 0..<(EventQueue.maxAskingPerHome * 3) {
            _ = queue.offer(line("."), hook("/home/a", rid: "s\(n)", held: true), generation: 1)
        }
        #expect(queue.budget.held.events == 10)
        #expect(queue.offer(line("end"), end("shown", home: "/home/a"), generation: 1) == .queued)
        #expect(await labels(queue, 11).last == "end")
        // Sent again once there is room, it is one the relay was given.
        let last = "s\(EventQueue.maxAskingPerHome * 3 - 1)"
        #expect(queue.offer(line("."), hook("/home/a", rid: last, held: true), generation: 1) == .queued)
        #expect(queue.offer(line("."), end(last), generation: 1) == .queued)
    }

    /// It has a place past every limit, so a host must not be able to fill
    /// that place with whatever it likes.
    @Test("an end too long to be one breaks the helper off")
    func anOversizedEndOverflows() {
        let queue = EventQueue(limits: .standard)
        _ = queue.offer(line("."), hook("/home/a", rid: "r", held: true), generation: 1)
        #expect(queue.offer(line("end", bytes: EventQueue.maxHoldEndBytes + 1), end("r"), generation: 1)
            == .overflowed)
        // The longest path a home can have, escaped, still fits.
        #expect(EventQueue.maxHoldEndBytes > 3 * RemoteMirror.maxRemotePathBytes + 200)
    }

    @Test("a held request nobody could answer is not queued")
    func aHeldRequestNeedsAnID() {
        let queue = stillQueue()
        #expect(queue.offer(line("."), hook("/home/a", rid: nil, held: true), generation: 1) == .empty)
        let long = String(repeating: "r", count: EventQueue.maxRequestIDBytes + 1)
        #expect(queue.offer(line("."), hook("/home/a", rid: long, held: true), generation: 1) == .empty)
    }

    /// A helper whose ends were lost, or that never sends them, must not
    /// have the Mac remember its requests without end, nor stop a home from
    /// asking once it has.
    @Test("the requests remembered for a home are bounded, the newest kept")
    func rememberedRequestsAreBounded() async {
        let queue = stillQueue()
        let asked = EventQueue.maxAskingPerHome + 5
        for n in 0..<asked {
            #expect(queue.offer(line("."), hook("/home/a", rid: "r\(n)", held: true), generation: 1) == .queued)
            _ = await queue.next()
        }
        #expect(queue.offer(line("."), end("r0"), generation: 1) == .empty)
        #expect(queue.offer(line("."), end("r\(asked - 1)"), generation: 1) == .queued)
        // Across homes there is a bound as well, which no real host reaches.
        let many = stillQueue()
        for n in 0..<EventQueue.maxAsking {
            #expect(many.offer(line("."), hook("/home/\(n)", rid: "r", held: true), generation: 1) == .queued)
            _ = await many.next()
        }
        #expect(many.offer(line("."), hook("/home/new", rid: "r", held: true), generation: 1) == .overflowed)
    }

    /// Its holds went with it, so every row waiting on one is wrong until
    /// the relay hears, and nothing it had queued can change that.
    @Test("an exited helper is the relay's next event, and what it had queued is gone")
    func anExitComesFirst() async {
        let queue = stillQueue()
        for n in 0..<10 {
            _ = queue.offer(line("a\(n)"), hook("/home/a", rid: "a\(n)", held: true), generation: 1)
        }
        queue.helperExited(generation: 1)
        #expect(queue.budget.held == (0, 0))
        // A line its reader was still on.
        #expect(queue.offer(line("late"), hook("/home/a", rid: "late", held: true), generation: 1) == .ignored)
        // The next helper's come after it, and its own requests start anew.
        #expect(queue.offer(line("new"), hook("/home/a", rid: "n", held: true), generation: 2) == .queued)
        #expect(queue.offer(line("."), end("a0"), generation: 2) == .empty)
        let exited = await queue.next()
        #expect(exited?.name == HelperEvent.helperExited)
        #expect(exited?.generation == 1)
        #expect(await labels(queue, 1) == ["new"])
        // Two exits with nobody reading are told as one, the newest.
        queue.helperExited(generation: 2)
        queue.helperExited(generation: 3)
        #expect(await queue.next()?.generation == 3)
        _ = queue.offer(line("last"), hook("/home/a"), generation: 4)
        #expect(await labels(queue, 1) == ["last"])
    }

    @Test("a reader waits for the next event, and ends with the queue or its own task")
    func aReaderWaits() async {
        let queue = stillQueue()
        let reader = Task { await queue.next()?.payload }
        try? await Task.sleep(for: .milliseconds(20))
        _ = queue.offer(line("one"), hook("/home/a"), generation: 1)
        #expect(await reader.value == line("one"))

        let cancelled = Task { await queue.next() == nil }
        try? await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        #expect(await cancelled.value)

        let other = stillQueue()
        _ = other.offer(line("kept"), hook("/home/a"), generation: 1)
        other.finish()
        // What was queued is still handed over, then the end.
        #expect(await other.next()?.payload == line("kept"))
        #expect(await other.next() == nil)
    }

    /// A number from the bundled helper, written there as a product.
    private func helperConstant(_ name: String) throws -> Int {
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let source = try String(contentsOf: script, encoding: .utf8)
        let line = try #require(source.split(separator: "\n").first { $0.hasPrefix(name + " = ") })
        return try line.dropFirst(name.count + 3).split(separator: "*").reduce(1) {
            $0 * (try #require(Int($1.trimmingCharacters(in: .whitespaces))))
        }
    }

    /// The helper decides what one home may send, and the Mac what one home
    /// may have waiting. A home the helper has let send must not then lose
    /// it here, and whatever it lets through must never end the helper.
    @Test("what the helper lets one home send fits here and never overflows the queue")
    func theHelpersOwnLimitsFit() throws {
        let mine = EventLimits.standard
        let burst = try helperConstant("HOME_EVENT_BURST"), rate = try helperConstant("HOME_EVENTS_PER_SECOND")
        let waiting = try helperConstant("EMIT_HOME_SHARE"), largest = try helperConstant("MAX_RELAYED_EVENT")
        #expect(mine.homeEvents >= burst + waiting)
        #expect(mine.homeBytes >= (try helperConstant("EMIT_HOME_BYTES")))
        #expect(mine.lineBytes >= largest)
        #expect(mine.queuedEvents >= (try helperConstant("EMIT_QUEUE_SIZE")))
        #expect(mine.queuedBytes >= (try helperConstant("EMIT_QUEUE_BYTES")))
        #expect(EventQueue.maxAskingPerHome >= 2 * (try helperConstant("MAX_HOLDS")))

        // Its burst, all it may have waiting and ten minutes at its rate,
        // with the relay standing still. Then another home of large events.
        let queue = EventQueue(limits: mine), small = Data(count: 400)
        for n in 0..<(burst + waiting + rate * 600) {
            let outcome = queue.offer(small, hook("/home/a", rid: "a\(n)", held: n % 3 == 0), generation: 1)
            if n < burst + waiting { #expect(outcome == .queued) }
            #expect(outcome != .overflowed)
        }
        let big = Data(count: largest)
        for n in 0..<40 {
            #expect(queue.offer(big, hook("/home/big", rid: "\(n)"), generation: 1) != .overflowed)
        }
        #expect(queue.offer(small, hook("/home/b", rid: "b", held: true), generation: 1) == .queued)
    }
}
