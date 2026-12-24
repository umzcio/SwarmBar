import Foundation

/// A permission prompt of one Grok session, told from its events.jsonl.
///
/// Grok writes one down as it draws it (`phase_changed` to permission_prompt,
/// then `permission_requested`) and again as it is answered
/// (`permission_resolved`, and the next phase). In between it writes nothing
/// more of the turn, so the newest of those records says whether one is up.
enum GrokPrompt {
    case open(Request)
    /// Grok's own word that none is.
    case none
    /// The events could not be read, or do not say: never the same as none.
    case unknown

    struct Request {
        var tool: String?
        /// The call it is about, which Grok 1.0 does not write.
        var callID: String?
        var asked: Date?
        var started: Started?
    }

    /// Whether a prompt from `asked` can be on a screen of a process that
    /// began at `began`. A Grok that is killed writes nothing more, so its
    /// prompt stays open in its events for good. The session goes on in a new
    /// process, and nothing asked before that began is still asked.
    static func isShown(_ asked: Date?, sinceProcessBegan began: Date?) -> Bool {
        guard let asked, let began else { return true }
        return asked >= began.addingTimeInterval(-ProcessIdentity.slack)
    }

    /// The start of the tool a prompt is about, which tells its call from the
    /// ones before it: when, in milliseconds since 1970, and how many tools
    /// were started since, that one included. A call that runs without
    /// asking takes less than a millisecond to start.
    struct Started: Equatable {
        var at: Int64
        var count: Int
    }

    /// What follows a prompt, or its answer, is a record or two, and some for
    /// each tool server. Past this many Grok did not write the file.
    private static let maxRecords = 1_000

    /// The prompt of the session in `directory`, from the end of its events:
    /// their last `window` bytes, drawn from `budget`.
    static func read(
        in directory: URL, window: Int = ClaudeCodeMonitor.tailBytes, budget: BoundedRead.Budget? = nil
    ) -> GrokPrompt {
        let events = directory.appendingPathComponent("events.jsonl", isDirectory: false)
        guard let size = BoundedRead.facts(of: events)?.size,
              case .data(let lines) = BoundedRead.tail(of: events, startingAt: window, budget: budget)
        else { return .unknown }
        // Without a hole, which only a host's mirror has.
        let isWhole = lines.count >= size && !lines.contains(0)
        var request: Request?
        for (position, record) in BoundedRead.Records(lines).enumerated() {
            guard position < maxRecords, let line = BoundedRead.json(record) as? [String: Any] else {
                return request.map { .open(started(nil, in: $0)) } ?? .unknown
            }
            func milliseconds() -> Int64? { time(line).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } }
            switch BoundedRead.name(line["type"]) {
            case "permission_requested" where request == nil:
                request = Request(
                    tool: BoundedRead.name(line["tool_name"]),
                    callID: ["tool_call_id", "toolCallId", "call_id"].lazy.compactMap { BoundedRead.name(line[$0]) }.first,
                    asked: time(line))
            case "phase_changed" where request == nil:
                guard BoundedRead.name(line["phase"]) == "permission_prompt" else { return .none }
                // Drawn, and what it is about not written yet.
                request = Request(asked: time(line))
            case "permission_resolved" where request == nil, "turn_started" where request == nil,
                 "turn_ended" where request == nil:
                return .none
            case "tool_started":
                guard let found = request, let at = milliseconds() else { continue }
                if let first = found.started {
                    guard at >= first.at else { return .open(found) }
                    request?.started?.count += 1
                } else if BoundedRead.name(line["tool_name"]) == found.tool {
                    request?.started = Started(at: at, count: 1)
                } else {
                    return .open(found)
                }
            default:
                continue
            }
        }
        guard let request else { return isWhole ? .none : .unknown }
        return .open(isWhole ? request : started(nil, in: request))
    }

    private static func started(_ started: Started?, in request: Request) -> Request {
        var request = request
        request.started = started
        return request
    }

    private static func time(_ line: [String: Any]) -> Date? {
        PlausibleDate.check(BoundedRead.name(line["ts"]).flatMap { ClaudeSessionParser.date($0) })
    }
}

/// The sessions of one ~/.grok, as a pass or a press finds them, to tell
/// whose prompts can be in front of whose.
///
/// Grok draws one prompt at a time in a terminal, the oldest first, and which
/// that is it writes nowhere. A subagent's is drawn in its parent's terminal,
/// with the same options in the same places, and leaves no trace in the
/// parent's files. One process holds every session opened in it (/new, the
/// dashboard), and its terminal shows any one of them. The keys for a harmless
/// request answered whichever prompt was in front. So a request is offered
/// for approval only while every session whose prompt could be there instead
/// says in its own events that it has none.
final class GrokSessions {
    static let subagentReason =
        "A Grok subagent in this session may be asking too, and SwarmBar cannot tell which request is on screen. Review it in the terminal."
    static let otherSessionReason =
        "Another Grok session in the same terminal may be asking too, and SwarmBar cannot tell which request is on screen. Review it in the terminal."

    /// What the events of other sessions may cost one pass, a few kilobytes
    /// each: a home holds as many as its owner likes, and lists as many as
    /// anybody's subagents. One not read may be asking.
    static let passBytes = 4 << 20
    private static let window = 4 << 10
    /// How far down subagents are looked for. Grok lists those of a subagent
    /// with the session a person opened as well.
    private static let maxNesting = 16

    /// Every session's directory, by the project it was started in.
    let projects: [[URL]]
    /// The same by the session's id, which Grok names the directory for. A
    /// subagent may run in another folder than its parent, so its directory
    /// can be under any project.
    private let named: [String: [URL]]
    /// The list of open sessions, by each one's id and by its process. Nil
    /// when it cannot be read.
    private let active: (byID: [String?: [GrokBuildMonitor.ActiveEntry]], byProcess: [Int?: [GrokBuildMonitor.ActiveEntry]])?
    private let isLive: (Int, Date?) -> Bool
    private let isLeftOut: (String) -> Bool
    private let budget: BoundedRead.Budget
    /// `lastAsked` of the sessions looked at, by their directory's path, and
    /// `askers` by the process. Every row of a home may have the same ones
    /// behind it, and what a home holds is for whoever owns it to say, so
    /// each is worked out once a pass.
    private var asked: [String: Date?] = [:]
    private var askersByProcess: [Int: Set<String?>] = [:]

    /// `isLive` is asked whether a listed pid is still the Grok process that
    /// opened the session then. `isLeftOut` says which files and directories
    /// the caller's look at a host left out (DiscoveryContext.isLeftOut).
    init(
        root: URL, isLive: @escaping (Int, Date?) -> Bool, isLeftOut: @escaping (String) -> Bool = { _ in false },
        bytes: Int = GrokSessions.passBytes
    ) {
        let files = FileManager.default
        func directories(in url: URL) -> [URL] {
            ((try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter(GrokBuildMonitor.isDirectory)
        }
        let projects = directories(in: root.appendingPathComponent("sessions")).map(directories)
        self.projects = projects
        named = Dictionary(grouping: projects.joined(), by: \.lastPathComponent)
        active = GrokBuildMonitor.activeEntries(root: root).map {
            (Dictionary(grouping: $0, by: \.id), Dictionary(grouping: $0, by: \.pid))
        }
        self.isLive = isLive
        self.isLeftOut = isLeftOut
        budget = BoundedRead.Budget(bytes: bytes)
    }

    /// The request waiting in the session in `directory`, or nil when it is
    /// at no prompt. `id` is the session's own, where its summary names one.
    func waiting(in directory: URL, id: String?) -> WaitingCall? {
        let ids = Set<String?>([directory.lastPathComponent, id ?? directory.lastPathComponent])
        let entries = ids.flatMap { active?.byID[$0] ?? [] }
        let began = Self.processBegan(entries)
        guard case .open(let request) = GrokPrompt.read(in: directory),
              GrokPrompt.isShown(request.asked, sinceProcessBegan: began)
        else { return nil }
        let call = GrokBuildMonitor.call(of: request, in: directory)
        guard call.prompt.offersApprove else { return call }
        if let below = lastAskedBelow(directory, depth: 0), GrokPrompt.isShown(below, sinceProcessBegan: began) {
            return .unreadable(Self.subagentReason)
        }
        guard active != nil, Set(entries.compactMap(\.pid)).allSatisfy({ askers(of: $0).isSubset(of: ids) })
        else { return .unreadable(Self.otherSessionReason) }
        return call
    }

    /// When the process of a session began, as every entry of it says. The
    /// earliest, should they differ: the fewer prompts are taken for old
    /// ones, the better.
    private static func processBegan(_ entries: [GrokBuildMonitor.ActiveEntry]) -> Date? {
        entries.contains { $0.processBegan == nil } ? nil : entries.compactMap(\.processBegan).min()
    }

    /// The sessions open in a process that may have a prompt in its terminal,
    /// of their own or a subagent's. Nil among them is an entry that names no
    /// session.
    private func askers(of pid: Int) -> Set<String?> {
        if let known = askersByProcess[pid] { return known }
        // An entry can be left by a process that is gone and whose number
        // this one got.
        let entries = (active?.byProcess[pid] ?? []).filter { $0.openedAt.map { isLive(pid, $0) } ?? true }
        let askers = Dictionary(grouping: entries, by: \.id).filter { id, entries in
            guard let id, let found = named[id] else { return true }
            let began = Self.processBegan(entries)
            return found.contains { directory in
                lastAsked(in: directory).map { GrokPrompt.isShown($0, sinceProcessBegan: began) } ?? false
            }
        }
        askersByProcess[pid] = Set(askers.keys)
        return Set(askers.keys)
    }

    /// When the newest prompt still open in the session in `directory`, or in
    /// a subagent of its however far down, was asked. Nil when there is none,
    /// and the distant future where one may be and nothing says when.
    private func lastAsked(in directory: URL, depth: Int = 0, hasEnded: () -> Bool = { false }) -> Date? {
        if let known = asked[directory.path] { return known }
        // Until it is known. A session that is its own subagent is not one
        // that Grok wrote down.
        asked[directory.path] = .distantFuture
        let last = [own(directory, hasEnded: hasEnded), lastAskedBelow(directory, depth: depth)].compactMap { $0 }.max()
        asked.updateValue(last, forKey: directory.path)
        return last
    }

    /// The same of its subagents alone.
    private func lastAskedBelow(_ directory: URL, depth: Int) -> Date? {
        guard depth < Self.maxNesting, let subagents = subagents(of: directory) else { return .distantFuture }
        var last: Date?
        for id in subagents {
            let isOver = { self.hasEnded(id, under: directory) }
            guard let found = named[id] else {
                if isOver() { continue }
                return .distantFuture
            }
            last = ([last] + found.map { lastAsked(in: $0, depth: depth + 1, hasEnded: isOver) }).compactMap { $0 }.max()
            if last == .distantFuture { break }
        }
        return last
    }

    /// The same of the session alone. `hasEnded` is asked only where its own
    /// events do not say.
    private func own(_ directory: URL, hasEnded: () -> Bool) -> Date? {
        var prompt = GrokPrompt.unknown
        if !isLeftOut(path(of: directory) + "/events.jsonl") {
            prompt = GrokPrompt.read(in: directory, window: Self.window, budget: budget)
            if case .unknown = prompt { prompt = GrokPrompt.read(in: directory, budget: budget) }
        }
        return switch prompt {
        case .open(let request): request.asked ?? .distantFuture
        case .none: nil
        case .unknown: hasEnded() ? nil : .distantFuture
        }
    }

    /// Whether Grok notes of a subagent that it is over, which it does beside
    /// the session that started it. A host lists that for as long as this one
    /// is open, and the subagent's events only while they are recent.
    private func hasEnded(_ id: String, under parent: URL) -> Bool {
        let note = "subagents/\(id)/meta.json"
        guard !isLeftOut(path(of: parent) + "/" + note),
              case .data(let data) = BoundedRead.read(
                  parent.appendingPathComponent(note, isDirectory: false), budget: budget),
              let status = BoundedRead.name((BoundedRead.json(data) as? [String: Any])?["status"])
        else { return false }
        return ["completed", "failed", "cancelled"].contains(status)
    }

    /// The ids of a session's subagents, by the directory Grok keeps on each,
    /// or nil when they could not be looked at.
    private func subagents(of directory: URL) -> [String]? {
        let list = directory.appendingPathComponent("subagents", isDirectory: true)
        guard !isLeftOut(path(of: directory) + "/subagents") else { return nil }
        do {
            return try FileManager.default.contentsOfDirectory(at: list, includingPropertiesForKeys: [.isDirectoryKey])
                .filter(GrokBuildMonitor.isDirectory).map(\.lastPathComponent)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    /// A session's directory, relative to the home. By its names: how the
    /// mirror of a host spells what is above them is its own affair.
    private func path(of directory: URL) -> String {
        ".grok/sessions/\(directory.deletingLastPathComponent().lastPathComponent)/\(directory.lastPathComponent)"
    }
}
