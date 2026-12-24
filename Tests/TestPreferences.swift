import Foundation
import Testing
@testable import SwarmBar

/// Preferences that go with the test that makes them.
///
/// A suite of its own for each test, once written to, left a file in the
/// Preferences folder of whoever ran the tests: thousands a day, for good.
/// Deleting it at the end does not help, since the system writes it again
/// some seconds later. Nothing here ever reaches that system.
final class TestPreferences: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // Only a name: nothing is read from it or written to it.
        super.init(suiteName: "swarmbar.tests")!
    }

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        willChangeValue(forKey: key)
        lock.withLock { values[key] = value }
        didChangeValue(forKey: key)
    }

    override func removeObject(forKey key: String) { set(nil, forKey: key) }
}

struct TestPreferencesTests {
    /// Every way the app reads and writes a preference goes through what is
    /// overridden, and none of it reaches a file.
    @Test func nothingLeavesTheTest() {
        let one = TestPreferences(), other = TestPreferences()
        let key = "key-\(UUID())"
        one.set(["a", "b"], forKey: key)
        #expect(one.stringArray(forKey: key) == ["a", "b"])
        one.set(Data([1, 2]), forKey: key)
        #expect(one.data(forKey: key) == Data([1, 2]))
        one.set("text", forKey: key)
        #expect(one.string(forKey: key) == "text")
        one.set(true, forKey: key)
        #expect(one.bool(forKey: key) && one.object(forKey: key) as? Bool == true)
        one.set(7, forKey: key)
        #expect(one.integer(forKey: key) == 7)
        #expect(other.object(forKey: key) == nil)
        #expect(UserDefaults(suiteName: "swarmbar.tests")?.object(forKey: key) == nil)
        one.removeObject(forKey: key)
        #expect(one.object(forKey: key) == nil)
    }
}
