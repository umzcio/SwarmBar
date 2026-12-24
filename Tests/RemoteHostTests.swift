import Foundation
import Testing
@testable import SwarmBar

@Suite("Remote host persistence")
struct RemoteHostTests {
    @Test("hosts round-trip through defaults")
    func roundTrips() throws {
        let defaults = TestPreferences()
        let hosts = [
            RemoteHost(alias: "devbox.ts", displayName: "devbox"),
            RemoteHost(alias: "alpha.ts", displayName: "alpha", isEnabled: false),
        ]
        RemoteHostStore.save(hosts, to: defaults)
        #expect(RemoteHostStore.load(from: defaults) == hosts)
    }

    @Test("an empty store loads as no hosts rather than failing")
    func emptyLoads() throws {
        let defaults = TestPreferences()
        #expect(RemoteHostStore.load(from: defaults).isEmpty)
    }

    @Test("corrupt stored data loads as no hosts rather than crashing")
    func corruptLoads() throws {
        let defaults = TestPreferences()
        defaults.set(Data("not json".utf8), forKey: RemoteHostStore.defaultsKey)
        #expect(RemoteHostStore.load(from: defaults).isEmpty)
    }

    @Test("display name defaults to the alias with its .ts suffix removed")
    func displayNameDefault() {
        #expect(RemoteHost(alias: "devbox.ts").displayName == "devbox")
        #expect(RemoteHost(alias: "devbox").displayName == "devbox")
    }
}
