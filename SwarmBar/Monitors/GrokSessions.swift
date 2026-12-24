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

        /// Whether it can be on a screen of a process that began at
        /// `began`. A Grok that is killed writes nothing more, so its prompt
        /// stays open in its events for good. The session goes on in a new
        /// process, and nothing asked before that began is still asked.
        func isShown(sinceProcessBegan began: Date?) -> Bool {
            guard let asked, let began else { return true }
            return asked >= began.addingTimeInterval(-ProcessIdentity.slack)
        }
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
    private static let maxRecords = 256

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
    static let passBytes = 16 << 20
    private static let window = 4 << 10

    /// Every session's directory, by the project it was started in.
    let projects: [[URL]]
    /// The same by the session's id, which Grok names the directory for. A
    /// subagent may run in another folder than its parent, so its directory
    /// can be under any project.
    private let named: [String: [URL]]
    /// Nil when the list of open sessions cannot be read.
    private let active: [Active]?
    private let isLeftOut: (String) -> Bool
    private let budget: BoundedRead.Budget
    /// What the events of another session said, by its directory's path. Read
    /// once a pass, however many rows ask.
    private var others: [String: GrokPrompt] = [:]

    private struct Active {
        var id: String?
        var pid: Int?
        var processBegan: Date?
        /// Left by a process that is gone and whose number this one got.
        var isLeftBehind: Bool
    }

    /// `isLive` is asked whether a listed pid is still the Grok process that
    /// opened the session then. `isLeftOut` says which files and directories
    /// the caller's look at a host left out (DiscoveryContext.isLeftOut).
    init(
        root: URL, isLive: (Int, Date?) -> Bool, isLeftOut: @escaping (String) -> Bool = { _ in false },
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
        active = GrokBuildMonitor.activeEntries(root: root)?.map { entry in
            Active(id: entry.id, pid: entry.pid, processBegan: entry.processBegan, isLeftBehind: entry.pid.map { pid in
                entry.openedAt.map { !isLive(pid, $0) } ?? false
            } ?? false)
        }
        self.isLeftOut = isLeftOut
        budget = BoundedRead.Budget(bytes: bytes)
    }

    /// The request waiting in the session in `directory`, or nil when it is
    /// at no prompt. `id` is the session's own, where its summary names one.
    func waiting(in directory: URL, id: String?) -> WaitingCall? {
        let ids = Set([directory.lastPathComponent, id].compactMap { $0 })
        let entries = active?.filter { $0.id.map(ids.contains) ?? false } ?? []
        // The earliest, should it be listed twice: the fewer prompts are
        // taken for old ones, the better.
        let began = entries.contains { $0.processBegan == nil } ? nil : entries.compactMap(\.processBegan).min()
        guard case .open(let request) = GrokPrompt.read(in: directory), request.isShown(sinceProcessBegan: began)
        else { return nil }
        let call = GrokBuildMonitor.call(of: request, in: directory)
        guard call.prompt.offersApprove else { return call }
        if subagentMayBeAsking(of: directory, processBegan: began) { return .unreadable(Self.subagentReason) }
        guard let active else { return .unreadable(Self.otherSessionReason) }
        let processes = Set(entries.compactMap(\.pid))
        let isAlone = active.allSatisfy { other in
            guard let pid = other.pid, processes.contains(pid), !other.isLeftBehind else { return true }
            guard let id = other.id else { return false }
            if ids.contains(id) { return true }
            guard let found = named[id] else { return false }
            return !found.contains {
                mayBeAsking($0, processBegan: began) || subagentMayBeAsking(of: $0, processBegan: began)
            }
        }
        return isAlone ? call : .unreadable(Self.otherSessionReason)
    }

    /// Whether a subagent of the session in `directory` may have a prompt
    /// open, or one of theirs. Grok 1.0 lists those with the session a
    /// person opened as well; each one's own list is looked at all the same.
    private func subagentMayBeAsking(of directory: URL, processBegan: Date?) -> Bool {
        var parents = [directory]
        var seen = Set<String>()
        while let parent = parents.popLast() {
            guard let subagents = subagents(of: parent) else { return true }
            for id in subagents where seen.insert(id).inserted {
                guard let found = named[id], !found.contains(where: { mayBeAsking($0, processBegan: processBegan) })
                else { return true }
                parents += found
            }
        }
        return false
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

    private func mayBeAsking(_ directory: URL, processBegan: Date?) -> Bool {
        let prompt = others[directory.path] ?? {
            guard !isLeftOut(path(of: directory) + "/events.jsonl") else { return .unknown }
            let last = GrokPrompt.read(in: directory, window: Self.window, budget: budget)
            guard case .unknown = last else { return last }
            return GrokPrompt.read(in: directory, budget: budget)
        }()
        others[directory.path] = prompt
        return switch prompt {
        case .open(let request): request.isShown(sinceProcessBegan: processBegan)
        case .none: false
        case .unknown: true
        }
    }
}
