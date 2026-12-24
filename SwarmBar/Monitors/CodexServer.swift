import CryptoKit
import Darwin
import Foundation

/// Answers one Codex approval through Codex's own background server, on this
/// Mac.
///
/// Since 0.157 a plain `codex` runs its sessions in one server per Codex
/// home, a process with no terminal, and an earlier one does where somebody
/// started such a server. That server holds the rollout open, so looking for
/// the session's terminal finds nothing to type into, and Approve reached
/// nobody. The server takes answers itself: a second client that joins the
/// session is sent the request that waits, with its exact command and
/// folder, and answers it by its number. What a screen shows does not come
/// into it, so two waiting prompts, one the terminal has dropped, and a
/// suspended or closed terminal are all answered right.
///
/// The server checks nothing about an answer. Everything is checked here,
/// and a check that cannot be made ends it. Three of the server's habits
/// shape the code:
///
/// - A request's number is one counter for all of its sessions, and starts
///   at 0 again when it does. Any client can approve any request by its
///   number, even one it never saw. So a number is used only on the
///   connection that brought it, once, and is never kept.
/// - Any reply to a request is an answer to it: "method not found" refuses
///   the command. And requests come to clients that asked for none. So every
///   request but the one is left alone, without a reply of any kind.
/// - Joining a session that is not waiting can load it, or set its queued
///   work going. So the server is asked first whether it waits.
///
/// Connect, answer, leave. It never starts, stops or updates a server. It
/// was tried on the real 0.150, 0.155, 0.157, 0.167, 0.179 and 0.180, and
/// what a later server says that it does not know ends in a refusal, not a
/// guess.
///
/// Network.framework cannot do this: its WebSocket gives up on a `.unix`
/// endpoint before it sends a byte. Hence a plain socket and the little of
/// WebSocket the server needs.
enum CodexServer {
    struct Request: Equatable, Sendable {
        var codexHome: URL
        var threadID: String
        /// The rollout's call id, matched as the server's itemId. Nil in code
        /// mode, where the server names the item itself and the rollout never
        /// holds that name.
        var callID: String?
        /// The exact command the row showed, without the workdir line the
        /// row adds.
        var command: String
        /// The absolute folder it runs in, as Codex spells it: the call's
        /// workdir joined to the turn's folder, with `.`, `..` and empty
        /// parts taken out and links left as written. The bytes are compared,
        /// but for a slash at the end. No link is followed to make two
        /// spellings agree, because where one leads can change between this
        /// look and the command's start.
        var directory: String
    }

    enum Outcome: Equatable, Sendable {
        case answered
        /// No server for this home, or it does not have the session loaded,
        /// so another process holds it and the terminal path applies.
        case notServed(String)
        /// The server has the session, or it could not be told who has, and
        /// nothing was answered. Never type instead: with no prompt in
        /// front, `y` becomes text and ESC interrupts the turn.
        case refused(String)
        /// The answer was sent and its effect could not be confirmed. Never
        /// retried.
        case unconfirmed(String)
    }

    /// Blocking, bounded in time and bytes. Call it off the main actor.
    static func answer(_ request: Request, allow: Bool) -> Outcome {
        answer(request, allow: allow, limits: Limits())
    }

    /// The same with what tests replace: the waits, the folder that stands
    /// in for /tmp, and who owns the process at the other end. The app always
    /// uses the real ones.
    static func answer(
        _ request: Request, allow: Bool, limits: Limits,
        base: String = "/tmp", peerOwner: (Int32) -> uid_t? = CodexServer.peerOwner(of:)
    ) -> Outcome {
        do throws(Stop) {
            return try exchange(request, allow: allow, limits: limits, base: base, peerOwner: peerOwner)
        } catch {
            return error.outcome
        }
    }

    /// Which of `sessions` the server of their Codex home has waiting on an
    /// approval. None where there is no server, or it cannot be asked or
    /// understood. It joins no session and answers nothing: it only asks how
    /// each stands, as `answer` does first, on one connection. Blocking, for
    /// `limits.seconds` at the most.
    static func waiting(
        among sessions: [UUID], codexHome: URL, limits: Limits = Limits(seconds: 1.5),
        base: String = "/tmp", peerOwner: (Int32) -> uid_t? = CodexServer.peerOwner(of:)
    ) -> Set<UUID> {
        var waiting: Set<UUID> = []
        do throws(Stop) {
            // Of no session, so whatever the server sends is nobody's here.
            let nothing = Request(codexHome: codexHome, threadID: "", callID: nil, command: "", directory: "")
            let link = try connect(nothing, thread: "", limits: limits, base: base, peerOwner: peerOwner)
            defer { link.close() }
            for session in sessions {
                if case .waiting = try standing(of: session.uuidString.lowercased(), on: link) { waiting.insert(session) }
            }
        } catch {
            // What was heard until then stands.
        }
        return waiting
    }

    /// How SwarmBar introduces itself.
    ///
    /// The server takes on the name of whoever connects: it puts it in the
    /// User-Agent of every session's requests to the model provider, and
    /// writes it into new sessions as where they came from. This name, which
    /// Codex's own check of its server uses, is one of the two it does not
    /// take on. The title says who it really is.
    static let clientInfo = ["name": "codex_app_server_daemon", "title": "SwarmBar", "version": "0"]

    /// Seconds, and bytes read.
    struct Limits: Sendable {
        /// Everything, from connect to close.
        var seconds = 6.0
        /// For the request to come once the session is joined.
        var appear = 1.5
        /// With no call id to go by, for a second request like the first.
        var settle = 0.15
        /// For the server to say the request is settled, and then, after a
        /// no, that the command was refused.
        var confirm = 2.0
        /// For an approved command to end. After that it is still running.
        var running = 0.4
        var bytes = 8 << 20
        /// One message.
        var message = 4 << 20
    }

    /// What the outcomes say, as a row can show it. Fixed text throughout:
    /// nothing the server sent is ever shown.
    ///
    /// Codex may still wait after a refusal, so each says where to answer. Only
    /// `notWaiting` and `gone` call it over, and only on the server's word for
    /// it: somebody told so by mistake walks away from a Codex that waits.
    enum Reason {
        static let noServer = "Codex has no background server running for this session."
        static let notLoaded = "Codex's background server does not hold this session."
        static let unchecked = "SwarmBar could not check Codex's background server. Answer it in the terminal."
        static let misplaced = "Codex's background server is not where SwarmBar expects it. Answer it in the terminal."
        static let unclear = "SwarmBar does not understand what Codex's background server said. Answer it in the terminal."
        static let slow = "Codex's background server took too long. Answer it in the terminal."
        static let closed = "Codex's background server closed the connection. Answer it in the terminal."
        static let restarting = "Codex's background server is restarting. Answer it in the terminal."
        static let notWaiting = "Codex is no longer waiting for an approval in this session."
        static let subagent = "A Codex subagent is asking. Answer it in the terminal."
        static let gone = "Codex is no longer asking about this command."
        static let several = "Codex is asking about this command more than once, and SwarmBar cannot tell which one this is. Answer it in the terminal."
        static let different = "Codex is asking about a different command or folder. Answer it in the terminal."
        static let notOffered = "Codex does not offer that answer here. Answer it in the terminal."
        static let unconfirmed = "The answer was sent, but Codex did not confirm it. Check the session in the terminal."
        static let overtaken = "Codex had already been given another answer. Check the session in the terminal."
        static let stopped = "The answer was sent, but the command was stopped, perhaps after it had started. Check the session in the terminal."

        static func other(_ what: String) -> String { "Codex is asking for \(what). Answer it in the terminal." }
        static let anything = "something other than this command"
        static let unmatched = "something SwarmBar cannot match to this command"
        static let input = "input to a running command"
        static let network = "network access"
        static let permissions = "extra permissions with this command"
        static let environment = "a command in another environment"
        static let unknown = "something this version of SwarmBar does not know"
        static let unreadable = "a command SwarmBar cannot read exactly"
    }

    /// Why an exchange ended early, as the outcome it comes to.
    struct Stop: Error, Equatable {
        let outcome: Outcome
        static func notServed(_ why: String) -> Stop { Stop(outcome: .notServed(why)) }
        static func refused(_ why: String) -> Stop { Stop(outcome: .refused(why)) }

        /// After a failed system call. Only "it is not there" says that no
        /// server is. A place that could not be looked at may well hold one.
        static func failed(_ code: Int32) -> Stop {
            code == ENOENT || code == ENOTDIR ? notServed(Reason.noServer) : refused(Reason.unchecked)
        }
    }

    // MARK: - The exchange

    private static func exchange(
        _ request: Request, allow: Bool, limits: Limits, base: String, peerOwner: (Int32) -> uid_t?
    ) throws(Stop) -> Outcome {
        // Foundation writes an id in upper case, Codex in lower.
        guard let thread = UUID(uuidString: request.threadID)?.uuidString.lowercased() else {
            throw .refused(Reason.unchecked)
        }
        let link = try connect(request, thread: thread, limits: limits, base: base, peerOwner: peerOwner)
        defer { link.close() }

        switch try standing(of: thread, on: link) {
        case .waiting: break
        case .elsewhere: throw .notServed(Reason.notLoaded)
        case .other(let why): throw .refused(why)
        }
        // Joining replays what waits. Nothing else may go along: a setting
        // sent here can have the session restarted with it, and without
        // excludeTurns its whole history comes back, megabytes of it.
        switch try link.call("thread/resume", ["threadId": thread, "excludeTurns": true]) {
        case .result: break
        case .error(let error):
            let why = (error["data"] as? [String: Any])?["reason"]
            throw .refused(same(why, "serverShuttingDown") ? Reason.restarting : Reason.unclear)
        }
        let appears = now() + limits.appear
        while link.heard.named.isEmpty, try link.next(by: appears) != nil {}
        // Asked again, so that whatever was settled meanwhile has been heard.
        switch try standing(of: thread, on: link) {
        case .waiting: break
        case .elsewhere: throw .refused(Reason.notWaiting)
        case .other(let why): throw .refused(why)
        }
        if request.callID == nil {
            // Waiting requests are handed over one at a time, and the reply
            // above can overtake the second. With no id to go by, one like
            // the first must be given the time to show itself.
            let settled = now() + limits.settle
            while try link.next(by: settled) != nil {}
        }

        // `cancel` is what ESC does: it ends the turn, and with it anything
        // else the turn is waiting on. `decline` would let the turn go on.
        let decision = allow ? "accept" : "cancel"
        let (asked, number) = try link.heard.pick(for: decision)

        // From here on the answer may have gone out, whatever goes wrong. So
        // nothing below says that it did not, and nothing sends it again.
        do throws(Stop) {
            try link.send(["id": number, "result": ["decision": decision]])
            let confirmed = now() + limits.confirm
            while !link.heard.resolved.contains(number) {
                guard try link.next(by: confirmed) != nil else { return .unconfirmed(Reason.unconfirmed) }
            }
            // The first answer counts and a later one is dropped without a
            // word, so only what became of the command tells whose this was.
            // A refusal is told at once. An approved command can run for hours.
            let told = now() + (allow ? limits.running : limits.confirm)
            while link.heard.fate(of: asked) == nil, try link.next(by: told) != nil {}
        } catch {
            return .unconfirmed(Reason.unconfirmed)
        }
        switch link.heard.fate(of: asked) {
        case .ran: return allow ? .answered : .unconfirmed(Reason.overtaken)
        case .refused: return allow ? .unconfirmed(Reason.overtaken) : .answered
        case .stopped: return .unconfirmed(allow ? Reason.stopped : Reason.unconfirmed)
        case .cutShort: return allow ? .unconfirmed(Reason.unconfirmed) : .answered
        case .unclear: return .unconfirmed(Reason.unconfirmed)
        case nil: return allow ? .answered : .unconfirmed(Reason.unconfirmed)
        }
    }

    /// A connection to the server of the request's Codex home, introduced and
    /// known to be that home's.
    private static func connect(
        _ request: Request, thread: String, limits: Limits, base: String, peerOwner: (Int32) -> uid_t?
    ) throws(Stop) -> Link {
        let place = try locate(home: request.codexHome.path, base: base)
        let link = try Link.open(
            to: place, hearing: Heard(thread: thread, request: request), limits: limits, peerOwner: peerOwner)
        do throws(Stop) {
            // Without experimentalApi the server leaves out that a command
            // also asks for extra permissions, and says nothing about leaving
            // it out.
            guard case .result(let hello) = try link.call("initialize", [
                "clientInfo": clientInfo,
                "capabilities": ["experimentalApi": true, "optOutNotificationMethods": unneeded] as [String: Any],
            ]) else { throw .refused(Reason.unclear) }
            // Compared as text. The path is the server's word, and looking up
            // a path somebody else chose can hang on a mount for good.
            guard [request.codexHome.path, place.home].contains(where: { same(hello["codexHome"], $0) }) else {
                throw .refused(Reason.misplaced)
            }
            try link.send(["method": "initialized"])
        } catch {
            link.close()
            throw error
        }
        return link
    }

    private enum Standing {
        /// Loaded in this server, and waiting on an approval of some kind.
        case waiting
        /// Not loaded here, by the server's own word.
        case elsewhere
        case other(String)
    }

    /// What the server says of the session. A question that changes nothing.
    private static func standing(of thread: String, on link: Link) throws(Stop) -> Standing {
        let result: [String: Any]
        switch try link.call("thread/read", ["threadId": thread]) {
        case .result(let reply): result = reply
        case .error(let error):
            // How it speaks of a session it has no record of. Any other
            // error is a look that failed, which says nothing.
            return same(error["message"], "thread not loaded: \(thread)") ? .elsewhere : .other(Reason.unclear)
        }
        guard let session = result["thread"] as? [String: Any], same(session["id"], thread),
              let status = session["status"] as? [String: Any]
        else { return .other(Reason.unclear) }
        switch status["type"] as? String {
        case "notLoaded":
            return .elsewhere
        case "idle", "systemError":
            return .other(Reason.notWaiting)
        case "active":
            guard let flags = status["activeFlags"] as? [Any] else { return .other(Reason.unclear) }
            guard flags.contains(where: { same($0, "waitingOnApproval") }) else {
                // A question to the person is no approval. Whatever else it
                // waits on may be one, by the name a later server has for it.
                let known = flags.allSatisfy { same($0, "waitingOnUserInput") }
                return .other(known ? Reason.notWaiting : Reason.unclear)
            }
            // Codex leaves a subagent's prompt on the terminal after another
            // client answers it, looking as if it still waited.
            return given(session["parentThreadId"]) ? .other(Reason.subagent) : .waiting
        default:
            return .other(Reason.unclear)
        }
    }

    // MARK: - What the server says

    /// One request the server sent on this connection.
    struct Asked {
        /// Nil when it is no whole number, which could not be given back exactly.
        let number: Int64?
        let method: String
        let params: [String: Any]
        /// The command itself, out of the shell line, when it can be read.
        let script: [UInt8]?

        init(number: Int64?, method: String, params: [String: Any]) {
            self.number = number
            self.method = method
            self.params = params
            script = method == CodexServer.approval
                ? (params["command"] as? String).flatMap(CodexServer.script(of:)) : nil
        }

        /// Whether it asks for the command and folder the row showed. Bytes:
        /// Swift's == calls `;` and U+037E equal, and `é` in two spellings.
        func shows(_ request: Request) -> Bool {
            guard let script, script.elementsEqual(request.command.utf8),
                  let folder = (params["cwd"] as? String).flatMap(Self.folder)
            else { return false }
            return folder == Self.folder(request.directory)
        }

        /// A whole path's bytes without a slash at the end, or nil for
        /// anything else. Codex keeps the slash a workdir ends in, and with
        /// or without one it is the same folder, whatever its name links to.
        private static func folder(_ path: String) -> [UInt8]? {
            var bytes = Array(path.utf8)
            guard bytes.first == UInt8(ascii: "/") else { return nil }
            while bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
            return bytes
        }
    }

    /// What became of a command that was asked about.
    enum Fate {
        case ran, refused
        /// It was stopped, by an ESC at the moment of its approval, say, or by
        /// another client's reply that Codex could not read. Codex does not
        /// say how far it got, and after such an ESC it had often started.
        case stopped
        /// Its turn was cut short, and nothing was said of it. A no does that,
        /// and so does an ESC after a yes, with the command running on. After
        /// our no it has to do, because servers before 0.179 say no more.
        case cutShort
        case unclear
    }

    /// What has come over this connection that bears on one session's request.
    struct Heard {
        let thread: String
        let request: Request
        /// The session's requests the click may mean: the ones with the
        /// row's call id or, without one, with its command and folder.
        private(set) var named: [Asked] = []
        /// The numbers of settled requests.
        private(set) var resolved: Set<Int64> = []
        private var numbers: Set<Int64> = []
        private var repeated: Set<Int64> = []
        /// What the end of this session's commands and turns says, by id.
        private var items: [[UInt8]: Fate] = [:]
        private var turns: [[UInt8]: Fate] = [:]

        init(thread: String, request: Request) {
            self.thread = thread
            self.request = request
        }

        mutating func note(_ message: [String: Any]) {
            guard let method = message["method"] as? String else { return }
            let params = message["params"] as? [String: Any] ?? [:]
            let mine = same(params["threadId"], thread)
            if given(message["id"]) {
                let number = wholeNumber(message["id"])
                if let number, !numbers.insert(number).inserted { repeated.insert(number) }
                guard mine else { return }
                let asked = Asked(number: number, method: method, params: params)
                let meant = request.callID.map { same(params["itemId"], $0) } ?? asked.shows(request)
                if meant { named.append(asked) }
                return
            }
            switch method {
            case "serverRequest/resolved":
                if let number = wholeNumber(params["requestId"]) { resolved.insert(number) }
            case "item/completed" where mine:
                guard let item = params["item"] as? [String: Any], let id = item["id"] as? String else { return }
                items[Array(id.utf8)] = switch item["status"] as? String {
                case "completed": .ran
                case "failed": given(item["exitCode"]) ? .ran : .stopped
                case "declined": .refused
                default: .unclear
                }
            case "turn/completed" where mine:
                guard let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String else { return }
                turns[Array(id.utf8)] = same(turn["status"], "interrupted") ? .cutShort : .unclear
            default:
                break
            }
        }

        /// The one request to answer, and the number to answer it by.
        func pick(for decision: String) throws(Stop) -> (Asked, Int64) {
            // The server has said that the session waits, so when nothing
            // fits, something waits all the same. It may be the row's own: the
            // server keeps some requests from this client without a word, and
            // without a call id one in a shell not known here goes unseen.
            // Only a request that came and was then settled is over.
            guard !named.isEmpty else { throw .refused(Reason.other(Reason.unmatched)) }
            let waiting = named.filter { asked in !(asked.number.map(resolved.contains) ?? false) }
            guard let asked = waiting.first else { throw .refused(Reason.gone) }
            guard waiting.count == 1 else { throw .refused(Reason.several) }
            // Without the two ids nothing would tell what became of it.
            guard let number = asked.number, !repeated.contains(number),
                  asked.params["itemId"] is String, asked.params["turnId"] is String
            else { throw .refused(Reason.unclear) }
            guard asked.method == approval else { throw .refused(Reason.other(Reason.anything)) }
            if let more = extra(in: asked.params) { throw .refused(Reason.other(more)) }
            guard asked.script != nil else { throw .refused(Reason.other(Reason.unreadable)) }
            guard asked.shows(request) else { throw .refused(Reason.different) }
            guard let offered = asked.params["availableDecisions"] as? [Any],
                  offered.contains(where: { same($0, decision) })
            else { throw .refused(Reason.notOffered) }
            return (asked, number)
        }

        /// What became of the command, or nil while nothing has been said.
        ///
        /// Before 0.179 a refused command is not spoken of at all. There only
        /// the interrupted turn shows it.
        func fate(of asked: Asked) -> Fate? {
            func look(_ list: [[UInt8]: Fate], _ key: String) -> Fate? {
                (asked.params[key] as? String).flatMap { list[Array($0.utf8)] }
            }
            return look(items, "itemId") ?? look(turns, "turnId")
        }
    }

    /// The one kind of request answered here.
    static let approval = "item/commandExecution/requestApproval"

    /// What a plain command request may hold. Any other field means Codex is
    /// asking for something this version cannot show.
    private static let known: Set<String> = [
        "kind", "threadId", "turnId", "itemId", "startedAtMs", "approvalId", "environmentId", "reason",
        "networkApprovalContext", "command", "cwd", "commandActions", "additionalPermissions",
        "proposedExecpolicyAmendment", "proposedNetworkPolicyAmendments", "availableDecisions",
    ]

    /// What a request asks for beyond one yes or no to one command started
    /// here, or nil when that is all it is. Input to a terminal is the one to
    /// watch: it carries the id of the command that opened the terminal.
    static func extra(in params: [String: Any]) -> String? {
        if same(params["kind"], "writeStdin") { return Reason.input }
        if !same(params["kind"], "command") || given(params["approvalId"]) { return Reason.anything }
        if given(params["networkApprovalContext"]) || given(params["proposedNetworkPolicyAmendments"]) {
            return Reason.network
        }
        if given(params["additionalPermissions"]) { return Reason.permissions }
        if !params.keys.allSatisfy(known.contains) { return Reason.unknown }
        return same(params["environmentId"], "local") ? nil : Reason.environment
    }

    /// Live output of a busy session, which is of no use here.
    static let unneeded = [
        "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta",
        "item/fileChange/patchUpdated", "item/plan/delta", "item/reasoning/summaryPartAdded",
        "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/mcpToolCall/progress",
        "thread/tokenUsage/updated", "account/rateLimits/updated", "turn/diff/updated", "turn/plan/updated",
    ]

    /// Whether a JSON value is this text, byte for byte.
    private static func same(_ value: Any?, _ text: String) -> Bool {
        (value as? String)?.utf8.elementsEqual(text.utf8) ?? false
    }

    private static func given(_ value: Any?) -> Bool { !(value == nil || value is NSNull) }

    /// A JSON whole number, exactly. `as? Int` would take `true` for 1.
    private static func wholeNumber(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number), NSNumber(value: number.int64Value) == number
        else { return nil }
        return number.int64Value
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    // MARK: - The shell line

    /// Nobody but root can put another program in these places. The person is
    /// shown the command alone, so a shell from anywhere else, a program
    /// called `bash` in the project say, would run unseen.
    private static let shells = ["/bin/zsh", "/bin/bash", "/bin/sh", "/usr/bin/zsh", "/usr/bin/bash", "/usr/bin/sh"]

    /// The command itself out of `/bin/zsh -lc '...'`, or nil when the line is
    /// anything else.
    static func script(of line: String) -> [UInt8]? {
        guard let argv = words(line), argv.count == 3,
              shells.contains(where: { argv[0].elementsEqual($0.utf8) }),
              ["-lc", "-c"].contains(where: { argv[1].elementsEqual($0.utf8) })
        else { return nil }
        return argv[2]
    }

    /// Splits a shell line into words, or nil when it is no plain list of
    /// them. Codex joins a command's argument list with shell quoting, and
    /// this undoes exactly that. In bytes, because Swift counts "\r\n" as one
    /// Character.
    static func words(_ line: String) -> [[UInt8]]? {
        var line = line
        line.makeContiguousUTF8()
        let text = Array(line.utf8), newline = UInt8(ascii: "\n"), backslash = UInt8(ascii: "\\")
        var words: [[UInt8]] = [], word: [UInt8] = [], begun = false, index = 0
        while index < text.count {
            let byte = text[index]
            index += 1
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), newline:
                if begun { words.append(word) }
                word = []
                begun = false
                continue
            case UInt8(ascii: "'"):
                guard let end = text[index...].firstIndex(of: byte) else { return nil }
                word += text[index..<end]
                index = end + 1
            case UInt8(ascii: "\""):
                while true {
                    guard index < text.count else { return nil }
                    let inner = text[index]
                    index += 1
                    if inner == byte { break }
                    if inner == backslash, index < text.count, "$`\"\\\n".utf8.contains(text[index]) {
                        if text[index] != newline { word.append(text[index]) }
                        index += 1
                    } else {
                        word.append(inner)
                    }
                }
            case backslash:
                guard index < text.count else { return nil }
                if text[index] != newline { word.append(text[index]) }
                index += 1
            default:
                word.append(byte)
            }
            begun = true
        }
        if begun { words.append(word) }
        return words
    }

    // MARK: - Finding the server

    private struct Place {
        let socket: String
        let owner: uid_t
        /// The home with its links followed.
        let home: String
    }

    /// The socket of this home's server, if it is exactly where Codex puts it
    /// and nobody else could have put it there.
    ///
    /// Codex keeps the sockets of all of a user's servers in one folder of
    /// that user's own, and leaves a link to it in the home. The socket is
    /// named after the link: the hash of the link's own path with every link
    /// before it followed. So a link that points anywhere else, at another
    /// home's server included, is not the one Codex made. Before 0.156 there
    /// was no link: the socket itself was there.
    private static func locate(home: String, base: String) throws(Stop) -> Place {
        let real = try followed(home)
        let link = try followed(real + "/app-server-control") + "/app-server-control.sock"
        var owner = stat(), folder = stat()
        guard stat(real, &owner) == 0 else { throw .failed(errno) }

        var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = readlink(link, &target, target.count)
        guard length >= 0 else {
            let code = errno
            guard code == EINVAL else { throw .failed(code) }
            // No link, so the socket itself, of a server from before 0.156.
            // One that was killed, or whose Mac restarted, leaves it in the
            // home for good, and whether anyone still listens only connecting
            // tells.
            return Place(socket: try ownSocket(link, of: owner.st_uid), owner: owner.st_uid, home: real)
        }
        let name = SHA256.hash(data: Data(link.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = try followed(base)
        let expected = root + "/codex-daemon-\(owner.st_uid)"
        let path = expected + "/" + name
        // A server that is killed leaves its link behind. In a home that was
        // moved since, or copied from another user or Mac, that link does not
        // fit, and Codex starts no server over it: it tells the person to do
        // without one, and the sessions run in their terminals. A refusal
        // would keep every answer from those. So where nothing is at its end,
        // nor at this home's own place, there is no server.
        if isAbsent(name, from: expected), leadsToNothing(target[..<length], root: root) {
            throw .notServed(Reason.noServer)
        }
        guard target[..<length].elementsEqual(path.utf8) else { throw .refused(Reason.misplaced) }

        // Anyone can make a folder of that name in /tmp first. Only the
        // owner's own, closed to everyone else, vouches for what is in it.
        guard lstat(expected, &folder) == 0 else { throw .failed(errno) }
        guard folder.st_mode & S_IFMT == S_IFDIR, folder.st_mode & 0o777 == 0o700,
              folder.st_uid == owner.st_uid
        else { throw .refused(Reason.misplaced) }
        return Place(socket: try ownSocket(path, of: owner.st_uid), owner: owner.st_uid, home: real)
    }

    /// `path`, if a socket of the home's owner is there.
    private static func ownSocket(_ path: String, of owner: uid_t) throws(Stop) -> String {
        var found = stat()
        guard lstat(path, &found) == 0 else { throw .failed(errno) }
        guard found.st_mode & S_IFMT == S_IFSOCK, found.st_uid == owner else { throw .refused(Reason.misplaced) }
        return path
    }

    /// Whether a look says that nothing called `name` is in `folder`. A folder
    /// that is a link is not looked into: anyone can make one in /tmp, and
    /// where it leads can hang.
    private static func isAbsent(_ name: String, from folder: String) -> Bool {
        var found = stat()
        guard lstat(folder, &found) == 0 else { return errno == ENOENT }
        return found.st_mode & S_IFMT == S_IFDIR && lstat(folder + "/" + name, &found) != 0 && errno == ENOENT
    }

    /// Whether a link ends where Codex puts a socket for some home, user or
    /// machine, and nothing is there. Any other path is not looked up: one
    /// that somebody else chose can hang on a mount for good.
    private static func leadsToNothing(_ end: ArraySlice<UInt8>, root: String) -> Bool {
        let shape = #/(?<folder>(?<root>.+)/codex-daemon-[0-9]+)/(?<name>[0-9a-f]{64})/#
        // The folder goes by its name where the link was made, which on a
        // Linux host is /tmp.
        guard let place = String(decoding: end, as: UTF8.self).wholeMatch(of: shape),
              [root, "/private/tmp", "/tmp"].contains(where: { $0.utf8.elementsEqual(place.root.utf8) })
        else { return false }
        return isAbsent(String(place.name), from: String(place.folder))
    }

    private static func followed(_ path: String) throws(Stop) -> String {
        guard let real = realpath(path, nil) else { throw .failed(errno) }
        defer { free(real) }
        return String(cString: real)
    }

    /// The user the process at the other end runs as.
    static func peerOwner(of fd: Int32) -> uid_t? {
        var user: uid_t = 0, group: gid_t = 0
        return getpeereid(fd, &user, &group) == 0 ? user : nil
    }

    /// A socket that never blocks, raises no signal when the other end is
    /// gone, and is not passed on to the programs this app starts.
    static func openSocket() throws(Stop) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .refused(Reason.unchecked) }
        var on: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            Darwin.close(fd)
            throw .refused(Reason.unchecked)
        }
        return fd
    }

    // MARK: - The connection

    /// A WebSocket on a unix socket, carrying one JSON message per text frame.
    ///
    /// Every wait ends at the exchange's one deadline, for reading and for
    /// writing alike, so a server that stalls anywhere, or never reads what
    /// it is sent, costs no more than that.
    private final class Link {
        enum Reply { case result([String: Any]), error([String: Any]) }

        private(set) var heard: Heard
        private let fd: Int32
        private let limits: Limits
        private let deadline: Double
        private var frames: Frames
        private var chunk = [UInt8](repeating: 0, count: 64 << 10)
        private var received = 0
        private var calls: Int64 = 0
        /// Whether the server can still make sense of a frame from here.
        private var speaking = false

        private init(fd: Int32, hearing heard: Heard, limits: Limits) {
            self.fd = fd
            self.heard = heard
            self.limits = limits
            deadline = now() + limits.seconds
            frames = Frames(limit: limits.message)
        }

        static func open(
            to place: Place, hearing heard: Heard, limits: Limits, peerOwner: (Int32) -> uid_t?
        ) throws(Stop) -> Link {
            let link = Link(fd: try openSocket(), hearing: heard, limits: limits)
            do throws(Stop) {
                try link.connect(to: place.socket)
                guard peerOwner(link.fd) == place.owner else { throw .refused(Reason.misplaced) }
                try link.upgrade()
            } catch {
                link.close()
                throw error
            }
            return link
        }

        /// Says goodbye if there is room for it, without waiting, and closes.
        func close() {
            if speaking {
                let goodbye = Frames.masked(8, [0x03, 0xE8])
                _ = goodbye.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            }
            Darwin.close(fd)
        }

        private func connect(to path: String) throws(Stop) {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
                throw .refused(Reason.unchecked)
            }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result != 0 else { return }
            // A server that crashed leaves its socket behind, with nobody
            // listening. macOS says the same of one whose queue is full. The
            // terminal path, which this leads to, asks for its own proof.
            let code = errno
            throw code == ECONNREFUSED ? .notServed(Reason.noServer) : .failed(code)
        }

        private func upgrade() throws(Stop) {
            let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
            try write(Array(("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n").utf8))
            var head: [UInt8] = [], looked = 0
            while let bytes = try receive(by: nil) {
                head += bytes
                while looked + 4 <= head.count, !head[looked..<looked + 4].elementsEqual("\r\n\r\n".utf8) {
                    looked += 1
                }
                if looked + 4 <= head.count { break }
                guard head.count <= 16 << 10 else { throw .refused(Reason.unclear) }
            }
            guard accepts(Array(head[..<looked]), key: key) else { throw .refused(Reason.unclear) }
            frames.append(head[(looked + 4)...])
            speaking = true
        }

        func send(_ message: [String: Any]) throws(Stop) {
            guard let text = try? JSONSerialization.data(
                withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes])
            else { throw .refused(Reason.unclear) }
            try write(Frames.masked(1, Array(text)))
        }

        /// Asks and waits for the reply, hearing whatever else comes first.
        func call(_ method: String, _ params: [String: Any]) throws(Stop) -> Reply {
            calls += 1
            try send(["id": calls, "method": method, "params": params])
            while let message = try next() {
                guard message["method"] == nil, wholeNumber(message["id"]) == calls else { continue }
                if let error = message["error"] as? [String: Any] { return .error(error) }
                guard let result = message["result"] as? [String: Any] else { break }
                return .result(result)
            }
            throw .refused(Reason.unclear)
        }

        /// The next message, heard, or nil when `by` came first.
        @discardableResult
        func next(by: Double? = nil) throws(Stop) -> [String: Any]? {
            while true {
                let event: Frames.Event?
                do throws(Frames.Fault) { event = try frames.next() } catch { throw .refused(Reason.unclear) }
                switch event {
                case .text(let bytes):
                    guard let message = (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any]
                    else { throw .refused(Reason.unclear) }
                    heard.note(message)
                    return message
                case .ping(let bytes):
                    try write(Frames.masked(10, bytes))
                case .close:
                    throw .refused(Reason.closed)
                case nil:
                    guard let bytes = try receive(by: by) else { return nil }
                    frames.append(bytes)
                }
            }
        }

        /// What has arrived, or nil when `by` came first.
        private func receive(by: Double?) throws(Stop) -> ArraySlice<UInt8>? {
            while true {
                guard try ready(POLLIN, by: min(by ?? deadline, deadline)) else {
                    if now() >= deadline { throw .refused(Reason.slow) }
                    return nil
                }
                let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EAGAIN || errno == EINTR { continue }
                guard count > 0 else {
                    speaking = false
                    throw .refused(Reason.closed)
                }
                received += count
                guard received <= limits.bytes else { throw .refused(Reason.unclear) }
                return chunk[..<count]
            }
        }

        private func write(_ bytes: [UInt8]) throws(Stop) {
            // Half a frame sent leaves the server waiting for its rest, and
            // nothing after it would be read for what it is.
            let spoke = speaking
            speaking = false
            var sent = 0
            while sent < bytes.count {
                guard try ready(POLLOUT, by: deadline) else { throw .refused(Reason.slow) }
                let count = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EAGAIN || errno == EINTR { continue }
                guard count > 0 else { throw .refused(Reason.closed) }
                sent += count
            }
            speaking = spoke
        }

        /// Whether the socket is ready before `by`. An end that has gone is
        /// ready too: the read or write that follows finds out.
        private func ready(_ what: Int32, by: Double) throws(Stop) -> Bool {
            while true {
                let left = by - now()
                guard left > 0 else { return false }
                var waiting = pollfd(fd: fd, events: Int16(what), revents: 0)
                let count = poll(&waiting, 1, Int32(min(left, 60) * 1000) + 1)
                if count > 0 { return true }
                guard count == 0 || errno == EINTR || errno == EAGAIN else { throw .refused(Reason.closed) }
            }
        }
    }

    /// Whether a response's head accepts the WebSocket that `key` asked for.
    static func accepts(_ head: [UInt8], key: String) -> Bool {
        let lines = head.split(separator: UInt8(ascii: "\n")).map { line in
            String(decoding: line.last == UInt8(ascii: "\r") ? line.dropLast() : line, as: UTF8.self)
        }
        guard let status = lines.first, status.split(separator: " ").prefix(2) == ["HTTP/1.1", "101"]
        else { return false }
        let proofs = lines.dropFirst().compactMap { line -> String? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "sec-websocket-accept" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return proofs == [Data(digest).base64EncodedString()]
    }

    /// The server's side of the WebSocket, taken apart as its bytes arrive.
    struct Frames {
        enum Event: Equatable { case text([UInt8]), ping([UInt8]), close }
        enum Fault: Error, Equatable { case malformed, tooLarge }

        /// The most one message may hold, however many pieces it comes in.
        let limit: Int
        private var bytes: [UInt8] = []
        /// Where the next frame starts in `bytes`.
        private var start = 0
        /// A message begun and not finished.
        private var text: [UInt8]?

        init(limit: Int) { self.limit = limit }

        mutating func append(_ more: ArraySlice<UInt8>) {
            bytes.removeFirst(start)
            start = 0
            bytes += more
        }

        /// What the next whole frame says, or nil until more bytes come. A
        /// size is judged as soon as it is announced, before any of it is
        /// waited for.
        mutating func next() throws(Fault) -> Event? {
            while bytes.count - start >= 2 {
                let last = bytes[start] & 0x80 != 0, code = bytes[start] & 0x0F
                // The three bits between belong to extensions, and none was
                // asked for. A server never masks.
                guard bytes[start] & 0x70 == 0, bytes[start + 1] & 0x80 == 0 else { throw .malformed }
                let short = Int(bytes[start + 1])
                switch code {
                case 0 where text != nil, 1 where text == nil: break
                case 8 where last && short < 126, 9 where last && short < 126, 10 where last && short < 126: break
                default: throw .malformed
                }
                let body = start + (short < 126 ? 2 : short == 126 ? 4 : 10)
                guard body <= bytes.count else { return nil }
                let size = short < 126
                    ? UInt64(short) : bytes[(start + 2)..<body].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard size <= UInt64(limit - (text?.count ?? 0)) else { throw .tooLarge }
                let end = body + Int(size)
                guard end <= bytes.count else { return nil }
                start = end
                switch code {
                case 8: return .close
                case 9: return .ping(Array(bytes[body..<end]))
                case 10: continue
                default:
                    if text == nil { text = [] }
                    text! += bytes[body..<end]
                    guard last, let whole = text else { continue }
                    text = nil
                    return .text(whole)
                }
            }
            return nil
        }

        /// A whole frame from a client, which must mask what it sends.
        static func masked(_ code: UInt8, _ payload: [UInt8]) -> [UInt8] {
            let size = payload.count, mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
            var out: [UInt8] = [0x80 | code]
            if size < 126 {
                out.append(0x80 | UInt8(size))
            } else if size < 65536 {
                out += [0x80 | 126, UInt8(size >> 8), UInt8(size & 255)]
            } else {
                out.append(0x80 | 127)
                out += (0..<8).reversed().map { UInt8((size >> ($0 * 8)) & 255) }
            }
            return out + mask + payload.enumerated().map { $1 ^ mask[$0 % 4] }
        }
    }
}
