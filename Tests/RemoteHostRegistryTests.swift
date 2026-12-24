import Foundation
import Testing
@testable import SwarmBar

@Suite("Remote host registry")
@MainActor
struct RemoteHostRegistryTests {
    private let defaults = UserDefaults(suiteName: "test-\(UUID())")!

    @Test func legacyEntryDecodesAsEveryUser() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","alias":"devbox.ts","displayName":"devbox","isEnabled":true}]"#
        defaults.set(Data(json.utf8), forKey: RemoteHostStore.defaultsKey)
        let registry = RemoteHostRegistry(defaults: defaults)
        #expect(registry.hosts.first?.watchAs == .everyUser)
        #expect(registry.hosts.first?.approvalsOff == [])
    }

    /// Watched as every user once, a host has root's helper on it until
    /// someone takes it off, whichever way it is picked after and whatever
    /// copy of it is written back.
    @Test func aHostOnceWatchedAsEveryUserIsRememberedSo() {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","alias":"devbox","displayName":"devbox","isEnabled":true}]"#
        defaults.set(Data(json.utf8), forKey: RemoteHostStore.defaultsKey)
        let registry = RemoteHostRegistry(defaults: defaults)
        #expect(registry.hosts[0].rootHelper == nil)
        var host = registry.hosts[0]
        host.watchAs = .loginUser
        registry.upsert(host)
        host.rootHelper = false
        registry.upsert(host.settingApprovals(false, for: .codex))
        #expect(registry.hosts[0].rootHelper == true)
        #expect(RemoteHostRegistry(defaults: defaults).hosts[0].rootHelper == true)
        // One that never was isn't.
        let other = RemoteHost(alias: "devbox-b", watchAs: .loginUser)
        registry.upsert(other)
        registry.upsert(other.settingApprovals(false, for: .codex))
        #expect(registry.host(id: other.id)?.rootHelper == nil)
    }

    @Test func upsertPersistsAndNotifies() {
        let registry = RemoteHostRegistry(defaults: defaults)
        var fired = 0
        registry.onChange = { fired += 1 }
        let host = RemoteHost(alias: "devbox.ts", watchAs: .loginUser)
        registry.upsert(host)
        #expect(fired == 1)
        let reloaded = RemoteHostRegistry(defaults: defaults)
        #expect(reloaded.hosts == [host])
        #expect(reloaded.host(id: host.id) == host)
    }

    @Test func legacyBlobWithOptionLikeAliasLoadsWithoutThatHost() {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","alias":"-oProxyCommand=x","displayName":"x","isEnabled":true},{"id":"7F9619FF-8B86-D011-B42D-00C04FC964FF","alias":"devbox","displayName":"devbox","isEnabled":true}]"#
        defaults.set(Data(json.utf8), forKey: RemoteHostStore.defaultsKey)
        let registry = RemoteHostRegistry(defaults: defaults)
        #expect(registry.hosts.map(\.alias) == ["devbox"])
    }

    @Test func upsertRefusesAliasesThatReadAsSSHOptions() {
        let registry = RemoteHostRegistry(defaults: defaults)
        #expect(registry.upsert(RemoteHost(alias: "-v")) == false)
        #expect(registry.upsert(RemoteHost(alias: "")) == false)
        #expect(registry.hosts.isEmpty)
        #expect(registry.upsert(RemoteHost(alias: "devbox")) == true)
    }

    @Test func removeForgetsHost() {
        let registry = RemoteHostRegistry(defaults: defaults)
        let host = RemoteHost(alias: "devbox.ts")
        registry.upsert(host)
        registry.remove(id: host.id)
        #expect(RemoteHostRegistry(defaults: defaults).host(id: host.id) == nil)
    }

    @Test func duplicateDisplayNameGetsSuffix() {
        let registry = RemoteHostRegistry(defaults: defaults)
        registry.upsert(RemoteHost(alias: "devbox.ts"))
        let second = RemoteHost(alias: "devbox-b.ts", displayName: "devbox")
        registry.upsert(second)
        #expect(registry.host(id: second.id)?.displayName == "devbox 2")
        let third = RemoteHost(alias: "devbox-c.ts", displayName: "devbox")
        registry.upsert(third)
        #expect(registry.host(id: third.id)?.displayName == "devbox 3")
    }

    @Test func approvalsOffRoundTrips() throws {
        let host = RemoteHost(alias: "devbox.ts", approvalsOff: [.claudeCode])
        let data = try JSONEncoder().encode(host)
        #expect(try JSONDecoder().decode(RemoteHost.self, from: data).approvalsOff == [.claudeCode])
    }
}
