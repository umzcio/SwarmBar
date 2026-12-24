import Foundation

/// Which account's agents a remote host is watched as. Phase 1a hosts all ran
/// as root, so a stored entry that predates this choice means `.everyUser`.
enum WatchAs: String, Codable, Sendable {
    case everyUser, loginUser
}

/// A configured remote host. Addressed by its ssh config alias, never by
/// tailnet IP, so ssh config and MagicDNS stay the single source of truth.
/// No credentials are stored here; ssh keys are.
struct RemoteHost: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var alias: String
    var displayName: String
    var isEnabled: Bool
    var watchAs: WatchAs
    /// Tools whose Approve and Deny buttons are withheld for this host.
    var approvalsOff: Set<AgentTool>
    /// Of a host watched as the login user, whether root's helper is on it,
    /// and perhaps the sudo rule that runs it. True if it was watched as
    /// every user before or a look found the helper there, false if a look
    /// found none, nil until one said. Kept with the host, because changing
    /// the pick takes neither away and the login user's helper can't say.
    var rootHelper: Bool? = nil

    init(id: UUID = UUID(), alias: String, displayName: String? = nil, isEnabled: Bool = true,
         watchAs: WatchAs = .everyUser, approvalsOff: Set<AgentTool> = []) {
        self.id = id
        self.alias = alias
        self.displayName = displayName ?? Self.defaultDisplayName(for: alias)
        self.isEnabled = isEnabled
        self.watchAs = watchAs
        self.approvalsOff = approvalsOff
    }

    /// Entries stored before the watch-as choice existed lack both new keys, so
    /// they must decode rather than make the whole host list load as empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        alias = try c.decode(String.self, forKey: .alias)
        displayName = try c.decode(String.self, forKey: .displayName)
        isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        watchAs = try c.decodeIfPresent(WatchAs.self, forKey: .watchAs) ?? .everyUser
        approvalsOff = try c.decodeIfPresent(Set<AgentTool>.self, forKey: .approvalsOff) ?? []
        rootHelper = try c.decodeIfPresent(Bool.self, forKey: .rootHelper)
    }

    static func defaultDisplayName(for alias: String) -> String {
        alias.hasSuffix(".ts") ? String(alias.dropLast(3)) : alias
    }

    /// Settings shows each switch as "approvals on", the opposite of what
    /// is stored, so the inversion lives in one place.
    func approvalsOn(for tool: AgentTool) -> Bool {
        !approvalsOff.contains(tool)
    }

    /// This host with one tool's approvals switched, to hand to the
    /// registry's upsert.
    func settingApprovals(_ on: Bool, for tool: AgentTool) -> RemoteHost {
        var host = self
        if on { host.approvalsOff.remove(tool) } else { host.approvalsOff.insert(tool) }
        return host
    }
}

enum RemoteHostStore {
    static let defaultsKey = "remoteHosts"

    static func load(from defaults: UserDefaults) -> [RemoteHost] {
        guard let data = defaults.data(forKey: defaultsKey),
              let hosts = try? JSONDecoder().decode([RemoteHost].self, from: data)
        else { return [] }
        // A legacy or hand-edited blob can hold an alias that ssh would read
        // as an option. Drop it here so no argv builder ever sees it; the
        // log names the count only, since the alias is the hostile part.
        let safe = hosts.filter { SSHConfigParser.isSafeAlias($0.alias) }
        if safe.count != hosts.count {
            SwarmLog.log("SwarmBar: dropped \(hosts.count - safe.count) remote host(s) with an unusable alias")
        }
        return safe
    }

    static func save(_ hosts: [RemoteHost], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
