import Foundation
import Testing
@testable import SwarmBar

@MainActor
struct ClaudeHookTransformTests {
    let bare = "{\"model\": \"opus\"}"

    @Test func installAddsAllFourEvents() throws {
        let out = try ClaudeHookTransform.install(bare, scriptPath: "/tmp/swarmbar-hook.sh")
        #expect(ClaudeHookTransform.isInstalled(out))
        for (event, timeout) in ClaudeHookTransform.events {
            #expect(out.contains("swarmbar-hook.sh' \(event)"))
            #expect(out.contains("\"timeout\" : \(timeout)"))
        }
        // Untouched settings survive.
        #expect(out.contains("\"model\""))
    }

    @Test func installIsIdempotentAndMovesScriptPath() throws {
        let once = try ClaudeHookTransform.install(bare, scriptPath: "/old/swarmbar-hook.sh")
        let twice = try ClaudeHookTransform.install(once, scriptPath: "/new/swarmbar-hook.sh")
        #expect(!twice.contains("/old/"))
        #expect(twice.contains("'/new/swarmbar-hook.sh' PermissionRequest"))
        // Exactly one entry per event.
        let occurrences = twice.components(separatedBy: "swarmbar-hook.sh' Stop").count - 1
        #expect(occurrences == 1)
    }

    /// A "hooks" SwarmBar emptied goes, so a config that had none before
    /// does not keep an empty one; one that still holds the user's stays.
    @Test func claudeUninstallDropsTheHooksItEmptied() throws {
        let installed = try ClaudeHookTransform.install(
            #"{"theme": "light"}"#, scriptPath: "/root/.swarmbar/swarmbar-remote-hook.sh", family: .remote)
        let out = try ClaudeHookTransform.uninstall(installed, family: .remote)
        #expect(!out.contains("hooks"))
        let mine = #"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "/x/mine.sh"}]}]}}"#
        let kept = try ClaudeHookTransform.uninstall(
            try ClaudeHookTransform.install(mine, scriptPath: "/root/.swarmbar/swarmbar-remote-hook.sh",
                                            family: .remote), family: .remote)
        #expect(kept.contains("/x/mine.sh"))
    }

    @Test func uninstallRemovesOnlySwarmBarEntries() throws {
        let mixed = """
        {"hooks": {"Stop": [
            {"hooks": [{"type": "command", "command": "bash /x/other-tool.sh"}]},
            {"hooks": [{"type": "command", "command": "bash /x/swarmbar-hook.sh Stop"}]}
        ]}}
        """
        let out = try ClaudeHookTransform.uninstall(mixed)
        #expect(!ClaudeHookTransform.isInstalled(out))
        #expect(out.contains("other-tool.sh"))
    }

    @Test func invalidJSONThrows() {
        #expect(throws: IntegrationTransformError.self) {
            _ = try ClaudeHookTransform.install("not json {", scriptPath: "/x")
        }
    }

    @Test func installQuotesPathsWithSpaces() throws {
        let path = "/Users/x/Library/Application Support/SwarmBar/swarmbar-hook.sh"
        let out = try ClaudeHookTransform.install(bare, scriptPath: path)
        #expect(out.contains("bash '\(path)' PermissionRequest"))
        #expect(ClaudeHookTransform.isInstalled(out))
        // A prior install at the same spaced path is replaced, not duplicated.
        let twice = try ClaudeHookTransform.install(out, scriptPath: path)
        #expect(twice.components(separatedBy: "swarmbar-hook.sh' Stop").count - 1 == 1)
    }
}

@MainActor
struct TomlHooksTransformTests {
    let base = """
    default_model = "kimi-code/kimi-for-coding"

    [thinking]
    enabled = true
    """

    @Test func installAppendsMarkedBlock() {
        let out = TomlHooksTransform.install(base, scriptPath: "/tmp/swarmbar-kimi-hook.sh")
        #expect(TomlHooksTransform.isInstalled(out))
        #expect(out.contains(TomlHooksTransform.beginMarker))
        #expect(out.contains("command = \"'/tmp/swarmbar-kimi-hook.sh' PermissionRequest\""))
        #expect(out.contains("[thinking]"))
    }

    @Test func uninstallRestoresOriginal() {
        let installed = TomlHooksTransform.install(base, scriptPath: "/tmp/swarmbar-kimi-hook.sh")
        let out = TomlHooksTransform.uninstall(installed)
        #expect(!TomlHooksTransform.isInstalled(out))
        #expect(out.contains("[thinking]"))
        #expect(!out.contains("[[hooks]]"))
    }

    /// Installing then removing gives back the very bytes of a file that
    /// ends in one newline, as editors save them, for both families, not
    /// the text plus a stray blank line. Any other ending is the backup's
    /// to restore.
    @Test func tomlRoundTripIsExact() {
        let saved = base + "\n"
        for family in [BridgeFamily.local, .remote] {
            let installed = TomlHooksTransform.install(saved, scriptPath: "/tmp/swarmbar-kimi-hook.sh", family: family)
            #expect(TomlHooksTransform.uninstall(installed, family: family) == saved)
        }
    }

    @Test func uninstallSweepsUnmarkedManualEntries() {
        let manual = base + """


        [[hooks]]
        event = "Stop"
        command = "/Users/example/GitHub/SwarmBar/scripts/swarmbar-kimi-hook.sh Stop"
        timeout = 5

        [[hooks]]
        event = "Stop"
        command = "/x/unrelated-hook.sh Stop"
        """
        let out = TomlHooksTransform.uninstall(manual)
        #expect(!out.contains("swarmbar"))
        #expect(out.contains("unrelated-hook.sh"))
    }

    @Test func installReplacesPriorInstall() {
        let once = TomlHooksTransform.install(base, scriptPath: "/old/swarmbar-kimi-hook.sh")
        let twice = TomlHooksTransform.install(once, scriptPath: "/new/swarmbar-kimi-hook.sh")
        #expect(!twice.contains("/old/"))
        let markers = twice.components(separatedBy: TomlHooksTransform.beginMarker).count - 1
        #expect(markers == 1)
    }

    @Test func installQuotesPathsWithSpaces() {
        let path = "/Users/x/Library/Application Support/SwarmBar/swarmbar-kimi-hook.sh"
        let out = TomlHooksTransform.install(base, scriptPath: path)
        #expect(out.contains("command = \"'\(path)' PermissionRequest\""))
        #expect(!TomlHooksTransform.uninstall(out).contains("swarmbar"))
        #expect(TomlHooksTransform.uninstall(out).contains("[thinking]"))
    }
}

@MainActor
struct OpenCodeConfigTransformTests {
    @Test func installAddsPluginEntry() throws {
        let out = try OpenCodeConfigTransform.install(
            "{\"$schema\": \"https://opencode.ai/config.json\"}",
            pluginSpec: "file:///x/plugins/swarmbar.js")
        #expect(OpenCodeConfigTransform.isInstalled(out))
        #expect(out.contains("file:///x/plugins/swarmbar.js"))
        #expect(out.contains("$schema"))
    }

    @Test func uninstallDropsEntryAndEmptyArray() throws {
        let installed = try OpenCodeConfigTransform.install("{}", pluginSpec: "file:///x/swarmbar.js")
        let out = try OpenCodeConfigTransform.uninstall(installed)
        #expect(!OpenCodeConfigTransform.isInstalled(out))
        #expect(!out.contains("\"plugin\""))
    }

    @Test func otherPluginsSurvive() throws {
        let config = "{\"plugin\": [\"some-other-plugin\"]}"
        let installed = try OpenCodeConfigTransform.install(config, pluginSpec: "file:///x/swarmbar.js")
        let removed = try OpenCodeConfigTransform.uninstall(installed)
        #expect(removed.contains("some-other-plugin"))
    }

    /// A "plugin" list holding anything but plain names (a [name, options]
    /// pair, say) is a hand edit. Reading it as [String] used to fail and
    /// fall back to an empty list, so install replaced the user's plugins
    /// with SwarmBar's and uninstall deleted them all.
    @Test func pluginListThatIsNotPlainNamesIsRefused() throws {
        let tuple = #"{"plugin": ["some-plugin", ["other-plugin", {"opt": true}]]}"#
        let withOurs = #"{"plugin": ["file:///x/swarmbar.js", ["other-plugin", {"opt": true}]]}"#
        for family in [BridgeFamily.local, .remote] {
            #expect(throws: IntegrationTransformError.self) {
                _ = try OpenCodeConfigTransform.install(tuple, pluginSpec: "file:///x/swarmbar.js", family: family)
            }
            #expect(throws: IntegrationTransformError.self) {
                _ = try OpenCodeConfigTransform.uninstall(withOurs, family: family)
            }
        }
        for odd in [#"{"plugin": "file:///x/swarmbar.js"}"#, #"{"plugin": [1, 2]}"#, #"{"plugin": {"a": 1}}"#] {
            #expect(throws: IntegrationTransformError.self) {
                _ = try OpenCodeConfigTransform.install(odd, pluginSpec: "file:///x/swarmbar.js")
            }
            #expect(throws: IntegrationTransformError.self) { _ = try OpenCodeConfigTransform.uninstall(odd) }
        }
        // Ours still reads as installed beside a pair.
        #expect(OpenCodeConfigTransform.isInstalled(withOurs))
        // A null list is no list.
        let fromNull = try OpenCodeConfigTransform.install(#"{"plugin": null}"#, pluginSpec: "file:///x/swarmbar.js")
        #expect(OpenCodeConfigTransform.isInstalled(fromNull))
    }

    @Test func commentedJsoncThrows() {
        #expect(throws: IntegrationTransformError.self) {
            _ = try OpenCodeConfigTransform.install(
                "// my config\n{\"a\": 1}", pluginSpec: "file:///x/swarmbar.js")
        }
    }

    private static let specs: [(BridgeFamily, String)] = [
        (.local, "file:///x/plugins/swarmbar.js"), (.remote, "file:///root/plugins/swarmbar-remote.js"),
    ]

    /// OpenCode follows the last permission rule that matches, so the order
    /// they are written in is part of the policy. The bridge once went in
    /// by reading the whole config into a dictionary and writing it back
    /// with sorted keys, which put a deny in front of the allow it was
    /// there to override. Now only the plugin list is written: take that
    /// out again and every byte is the person's own.
    @Test func onlyThePluginValueChanges() throws {
        let config = """
        {
          "$schema": "https://opencode.ai/config.json",
          "permission": {
            "webfetch": "ask",
            "mcp_*": "allow",
            "bash": {
              "git *": "allow",
              "* --force*": "deny",
              "*": "ask"
            },
            "*_delete": "deny"
          },
          "agent": { "review": { "permission": { "edit": "deny", "bash": { "npm *": "allow", "* publish*": "deny" } } } }
        }

        """
        for (family, spec) in Self.specs {
            let installed = try OpenCodeConfigTransform.install(config, pluginSpec: spec, family: family)
            #expect(OpenCodeConfigTransform.isInstalled(installed, family: family))
            let added = ",\n  \"plugin\": [\n    \"\(spec)\"\n  ]"
            #expect(installed.components(separatedBy: added).count == 2)
            #expect(installed.replacingOccurrences(of: added, with: "") == config)
            #expect(try OpenCodeConfigTransform.uninstall(installed, family: family) == config)
            // Already there, and nothing is written again.
            #expect(try OpenCodeConfigTransform.install(installed, pluginSpec: spec, family: family) == installed)
        }
        // Nothing of ours in it, and nothing to take out.
        #expect(try OpenCodeConfigTransform.uninstall(config) == config)
    }

    /// Whatever a file looks like, installing and then removing gives back
    /// its very bytes, and what is installed is a config that says the same.
    @Test func removingWhatWasInstalledGivesTheFileBack() throws {
        var originals = [
            "{}", "{}\n", "{ }", "{\n}\n", "{\n\n}", "  {}  ", "{}\r\n", "\u{FEFF}{}\n",
            #"{"a":1}"#, #"{"a": 1}"#, #"{ "a": 1 }"#, #"{"a": 1, "b": [1, 2]}"#, #"{"a": 1,"b":2 , "c" :3}"#,
            "{\n  \"a\": 1\n}", "{\n\t\"a\": 1,\n\t\"b\": {\n\t\t\"c\": []\n\t}\n}\n", "{\r\n    \"a\": 1\r\n}\r\n",
            "{\n\"a\": 1\n}\n", "{\n  \"a\": 1,\n\n  \"b\": 2,\n}\n", #"{"a": "}\"],{", "b\\": "\u00e9é\\" }"#,
            "{\n  \"a\" : 1,\n  \"b\" : {\n\n  }\n}\n", #"{"agent": {"plugin": ["x"], "plugin": 2}}"#,
        ]
        for list in ["[]", "[ ]", "[\n  ]", #"["x"]"#, #"[ "x" ]"#, #"["x","y"]"#, #"["x", "y",]"#, #"["x" , "y"]"#,
                     "[\n    \"x\"\n  ]", "[\n    \"x\",\n    \"y\"\n  ]"] {
            originals += ["{\"plugin\": \(list)}", "{\"plugin\":\(list),\"a\":1}",
                          "{\n  \"a\": 1,\n  \"plugin\": \(list)\n}\n", "{\n  \"plugin\": \(list),\n  \"a\": 1\n}\n"]
        }
        for original in originals {
            for (family, spec) in Self.specs {
                let installed = try OpenCodeConfigTransform.install(original, pluginSpec: spec, family: family)
                let shown = "\(original.debugDescription) became \(installed.debugDescription)"
                #expect(OpenCodeConfigTransform.isInstalled(installed, family: family), "\(shown)")
                #expect(try OpenCodeConfigTransform.uninstall(installed, family: family) == original, "\(shown)")
                #expect(try names(installed) == names(original) + [spec], "\(shown)")
                #expect(try withoutPlugins(installed).isEqual(withoutPlugins(original)), "\(shown)")
            }
        }
    }

    /// The same over configs nobody thought of, from a fixed seed: nested,
    /// oddly spaced, with brackets, quotes and escapes inside the strings.
    @Test func madeUpConfigsGoRoundUnchanged() throws {
        var random = SeededRandom(state: 20_261_223)
        for _ in 0..<600 {
            let original = MadeUpJSON.config(using: &random)
            let (family, spec) = Self.specs.randomElement(using: &random)!
            let installed = try OpenCodeConfigTransform.install(original, pluginSpec: spec, family: family)
            let shown = "\(original.debugDescription) became \(installed.debugDescription)"
            #expect(try OpenCodeConfigTransform.uninstall(installed, family: family) == original, "\(shown)")
            #expect(try names(installed) == names(original) + [spec], "\(shown)")
            #expect(try withoutPlugins(installed).isEqual(withoutPlugins(original)), "\(shown)")
        }
    }

    private func object(_ text: String) throws -> [String: Any] {
        let data = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func names(_ text: String) throws -> [String] { try object(text)["plugin"] as? [String] ?? [] }

    private func withoutPlugins(_ text: String) throws -> NSDictionary {
        try object(text).filter { $0.key != "plugin" } as NSDictionary
    }

    /// The list goes in the way the file is written: its indentation, its
    /// line endings, its spacing, and on one line when the file is.
    @Test func theListFollowsTheFilesOwnStyle() throws {
        let spec = "file:///x/swarmbar.js"
        for (original, expected) in [
            ("{}\n", "{\n  \"plugin\": [\n    \"\(spec)\"\n  ]\n}\n"),
            ("", "{\n  \"plugin\": [\n    \"\(spec)\"\n  ]\n}\n"),
            (#"{"a":1}"#, #"{"a":1,"plugin":["\#(spec)"]}"#),
            (#"{ "a": 1 }"#, #"{ "a": 1, "plugin": ["\#(spec)"] }"#),
            ("{\n\t\"a\": 1\n}", "{\n\t\"a\": 1,\n\t\"plugin\": [\n\t\t\"\(spec)\"\n\t]\n}"),
            ("{\r\n    \"a\": 1\r\n}", "{\r\n    \"a\": 1,\r\n    \"plugin\": [\r\n        \"\(spec)\"\r\n    ]\r\n}"),
            // As versions that wrote the whole file back left it.
            ("{\n  \"a\" : 1\n}\n", "{\n  \"a\" : 1,\n  \"plugin\" : [\n    \"\(spec)\"\n  ]\n}\n"),
            (#"{"plugin": ["x"]}"#, #"{"plugin": ["x", "\#(spec)"]}"#),
            (#"{"plugin": ["x","y"]}"#, #"{"plugin": ["x","y","\#(spec)"]}"#),
            ("{\"plugin\": [\n  \"x\"\n]}", "{\"plugin\": [\n  \"x\",\n  \"\(spec)\"\n]}"),
        ] {
            #expect(try OpenCodeConfigTransform.install(original, pluginSpec: spec) == expected)
        }
    }

    /// An entry of ours that is out of date is replaced where it stands,
    /// and any other of ours goes. Everyone else's keep their order.
    @Test func oursIsReplacedWhereItStands() throws {
        let old = #"{"plugin": ["a", "file:///old/swarmbar.js", "b", "/older/swarmbar.js", "c"], "z": 1, "a": 2}"#
        let new = try OpenCodeConfigTransform.install(old, pluginSpec: "file:///new/swarmbar.js")
        #expect(new == #"{"plugin": ["a", "file:///new/swarmbar.js", "b", "c"], "z": 1, "a": 2}"#)
        #expect(try OpenCodeConfigTransform.uninstall(old) == #"{"plugin": ["a", "b", "c"], "z": 1, "a": 2}"#)
        let first = #"{"plugin": ["/x/swarmbar.js", "/y/swarmbar.js", "b"], "z": 1}"#
        #expect(try OpenCodeConfigTransform.uninstall(first) == #"{"plugin": ["b"], "z": 1}"#)
    }

    /// Written by a version that sorted the whole file: only the list goes,
    /// wherever the sort put it.
    @Test func anOlderInstallIsTakenOutInPlace() throws {
        let sorted = "{\n  \"model\" : \"m\",\n  \"plugin\" : [\n    \"file:///x/swarmbar.js\"\n  ],\n  \"theme\" : \"t\"\n}\n"
        #expect(try OpenCodeConfigTransform.uninstall(sorted)
            == "{\n  \"model\" : \"m\",\n  \"theme\" : \"t\"\n}\n")
        let only = "{\n  \"plugin\" : [\n    \"file:///x/swarmbar.js\"\n  ]\n}\n"
        #expect(try OpenCodeConfigTransform.uninstall(only) == "{}\n")
    }

    /// OpenCode takes the last of two "plugin" lists and other readers the
    /// first, so an edit to either could be the one that is ignored. A key
    /// spelled with an escape is the same key.
    @Test func aRepeatedPluginKeyIsRefused() throws {
        for repeated in [#"{"plugin": ["a"], "plugin": ["b"]}"#,
                         #"{"plugin": ["file:///x/swarmbar.js"], "x": 1, "pl\u0075gin": []}"#] {
            #expect(throws: IntegrationTransformError.self) {
                _ = try OpenCodeConfigTransform.install(repeated, pluginSpec: "file:///x/swarmbar.js")
            }
            #expect(throws: IntegrationTransformError.self) { _ = try OpenCodeConfigTransform.uninstall(repeated) }
        }
        let escaped = #"{"pl\u0075gin": ["a"]}"#
        #expect(try OpenCodeConfigTransform.install(escaped, pluginSpec: "/x/swarmbar.js")
            == #"{"pl\u0075gin": ["a", "/x/swarmbar.js"]}"#)
    }

    /// Paths go in as JSON writes them, whatever they hold.
    @Test func thePathIsEscaped() throws {
        let spec = "file:///Users/a \"b\"\\c\u{E9}/swarmbar.js"
        let installed = try OpenCodeConfigTransform.install(#"{"a": 1}"#, pluginSpec: spec)
        #expect(try names(installed) == [spec])
        #expect(try OpenCodeConfigTransform.uninstall(installed) == #"{"a": 1}"#)
    }
}

/// Repeats the same numbers for the same seed (SplitMix64).
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// An OpenCode config as text, made up.
enum MadeUpJSON {
    private static let spaces = ["", "", " ", "  ", "\n", "\n  ", "\t", "\r\n    "]
    private static let strings = [
        #""a""#, #""}""#, #""],{""#, #""\\""#, #""\"plugin\": [""#, #""\u00e9""#, #""é""#, #""* --force*""#, #""""#,
        #""a: [""#,
    ]

    static func config(using random: inout SeededRandom) -> String {
        guard Bool.random(using: &random) else { return object(depth: 3, plugins: nil, &random) }
        let names = (0..<Int.random(in: 0...3, using: &random)).map { "\"other-\($0)\"" }
        return object(depth: 3, plugins: sequence(names, "[", "]", &random), &random)
    }

    private static func object(depth: Int, plugins: String?, _ random: inout SeededRandom) -> String {
        var members: [String] = []
        for index in 0..<Int.random(in: 0...4, using: &random) {
            let key = "\"k\(index)" + strings.randomElement(using: &random)!.dropFirst()
            members.append(key + space(&random) + ":" + space(&random) + value(depth: depth - 1, &random))
        }
        if let plugins {
            members.insert("\"plugin\":" + space(&random) + plugins,
                           at: Int.random(in: 0...members.count, using: &random))
        }
        return sequence(members, "{", "}", &random)
    }

    private static func value(depth: Int, _ random: inout SeededRandom) -> String {
        switch Int.random(in: 0..<(depth > 0 ? 6 : 4), using: &random) {
        case 0: return ["1", "-2.5e3", "0"].randomElement(using: &random)!
        case 1: return ["true", "false", "null"].randomElement(using: &random)!
        case 2, 3: return strings.randomElement(using: &random)!
        // A "plugin" further in is somebody else's.
        case 4: return object(depth: depth, plugins: Bool.random(using: &random) ? "7" : nil, &random)
        default:
            var elements: [String] = []
            for _ in 0..<Int.random(in: 0...3, using: &random) { elements.append(value(depth: depth - 1, &random)) }
            return sequence(elements, "[", "]", &random)
        }
    }

    /// Items between brackets, spaced at random, now and then with the
    /// trailing comma OpenCode allows.
    private static func sequence(
        _ items: [String], _ open: String, _ close: String, _ random: inout SeededRandom
    ) -> String {
        var text = open + space(&random)
        for (index, item) in items.enumerated() {
            text += item + space(&random)
            if index < items.count - 1 || Int.random(in: 0..<6, using: &random) == 0 {
                text += "," + space(&random)
            }
        }
        return text + close
    }

    private static func space(_ random: inout SeededRandom) -> String {
        spaces.randomElement(using: &random)!
    }
}

/// The OpenCode switch on this Mac, from the click to the files, in a home
/// made for the test.
@MainActor
struct OpenCodeToggleTests {
    private let home: URL
    private var config: URL { home.appendingPathComponent(".config/opencode/opencode.json") }
    private var plugin: URL { home.appendingPathComponent(".config/opencode/plugins/swarmbar.js") }
    private var backup: URL { config.appendingPathExtension("backup-swarmbar") }

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-toggle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)
    }

    private func data(_ url: URL) throws -> Data { try Data(contentsOf: url) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// On and off again leaves the very bytes there were, byte order mark
    /// and line endings included, and on adds one entry and nothing else.
    @Test func onAndOffLeavesTheFileAsItWas() throws {
        let text = "\u{FEFF}{\r\n  \"permission\": {\"bash\": {\"git *\": \"allow\", \"* --force*\": \"deny\"}},"
            + "\r\n  \"model\": \"m\"\r\n}\r\n"
        let original = Data(text.utf8)
        try original.write(to: config)
        let manager = IntegrationManager(home: home)

        manager.setEnabled(.openCode, true)
        #expect(manager.states[.openCode] == .installed)
        #expect(exists(plugin))
        #expect(try data(backup) == original)
        let entry = ",\r\n  \"plugin\": [\r\n    \"file://\(plugin.path)\"\r\n  ]"
        let installed = String(decoding: try data(config), as: UTF8.self)
        #expect(installed.replacingOccurrences(of: entry, with: "").utf8.elementsEqual(text.utf8))

        manager.setEnabled(.openCode, false)
        #expect(manager.states[.openCode] == .notInstalled)
        #expect(try data(config) == original)
        #expect(!exists(plugin))
    }

    /// A config this cannot edit is left alone, and so is everything else:
    /// no plugin file that nothing names, and no backup.
    @Test func aRefusedConfigChangesNothing() throws {
        for text in ["{\n  // mine\n}\n", #"{"plugin": [], "plugin": []}"#, #"{"plugin": [["a", {}]]}"#] {
            try Data(text.utf8).write(to: config)
            let manager = IntegrationManager(home: home)
            manager.setEnabled(.openCode, true)
            guard case .failed(let message)? = manager.states[.openCode] else {
                Issue.record("\(text) was not refused")
                continue
            }
            #expect(message.hasSuffix("edit it by hand"))
            #expect(try data(config) == Data(text.utf8))
            #expect(!exists(plugin))
            #expect(!exists(backup))
        }
    }

    /// With nothing to change, nothing is written: no config where there
    /// was none, no backup, no new file in place of the old one.
    @Test func switchingOffWhatIsNotThereWritesNothing() throws {
        let manager = IntegrationManager(home: home)
        manager.setEnabled(.openCode, false)
        #expect(!exists(config))

        try Data("{\"a\": 1}".utf8).write(to: config)
        let before = try FileManager.default.attributesOfItem(atPath: config.path)[.systemFileNumber] as? Int
        manager.setEnabled(.openCode, false)
        #expect(!exists(backup))
        #expect(try FileManager.default.attributesOfItem(atPath: config.path)[.systemFileNumber] as? Int == before)
    }

    /// A config an earlier version sorted. Saying so writes nothing, and
    /// putting the rules back leaves the plugin, and the backup, alone.
    @Test func reorderedRulesAreToldAndPutBackWhenAsked() throws {
        let sorted = try ReorderedOpenCodeConfig.rewritten()
        try Data(sorted.utf8).write(to: config)
        let manager = IntegrationManager(home: home)
        manager.refresh()
        #expect(!manager.openCodeRulesMoved, "there is no backup to go by")

        try Data(ReorderedOpenCodeConfig.original.utf8).write(to: backup)
        manager.refresh()
        #expect(manager.openCodeRulesMoved)
        #expect(try data(config) == Data(sorted.utf8))

        manager.restoreOpenCodeOrder()
        #expect(!manager.openCodeRulesMoved)
        #expect(manager.states[.openCode] == .installed)
        let restored = OpenCodeConfigTransform.restoringRuleOrder(sorted, from: ReorderedOpenCodeConfig.original)
        #expect(try data(config) == Data(try #require(restored).utf8))
        #expect(try data(backup) == Data(ReorderedOpenCodeConfig.original.utf8))
    }

    /// The backup sits beside the file a link leads to, which is the one
    /// written. A second config OpenCode also reads is looked at too.
    @Test func theOrderIsPutBackThroughALinkAndInEitherConfig() throws {
        let shared = home.appendingPathComponent("dotfiles.json")
        let sorted = try ReorderedOpenCodeConfig.rewritten()
        try Data(sorted.utf8).write(to: shared)
        try Data(ReorderedOpenCodeConfig.original.utf8)
            .write(to: shared.appendingPathExtension("backup-swarmbar"))
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: shared)
        try Data("{}\n".utf8).write(to: config.deletingPathExtension().appendingPathExtension("jsonc"))

        let manager = IntegrationManager(home: home)
        manager.refresh()
        #expect(manager.openCodeRulesMoved)
        manager.restoreOpenCodeOrder()
        #expect(!manager.openCodeRulesMoved)
        #expect(try data(shared) != Data(sorted.utf8))
        let type = try FileManager.default.attributesOfItem(atPath: config.path)[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
    }
}

/// An OpenCode config whose permission rules depend on their order, and
/// what turning the bridge on in an earlier version made of it.
enum ReorderedOpenCodeConfig {
    static let original = """
    {
      "$schema": "https://opencode.ai/config.json",
      "permission": {
        "webfetch": "ask",
        "mcp_*": "allow",
        "bash": { "git *": "allow", "* --force*": "deny" },
        "*_delete": "deny"
      },
      "agent": {
        "review": { "permission": { "npm *": "allow", "* publish*": "deny" }, "tools": { "forge_*": true, "*_push": false } }
      },
      "mode": { "plan": { "permission": { "edit": "allow", "*": "ask" } } },
      "tools": { "web_*": true, "*_post": false },
      "provider": { "z": { "temperature": 0.7 }, "a": {} }
    }

    """

    /// The whole file through a dictionary and back with sorted keys, as
    /// versions before the list was edited in place wrote it.
    static func rewritten(_ text: String = original, plugins: [String]? = ["file:///x/plugins/swarmbar.js"]) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let read = try JSONSerialization.jsonObject(with: Data((trimmed.isEmpty ? "{}" : trimmed).utf8))
        var root = try #require(read as? [String: Any])
        root["plugin"] = plugins
        let data = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// The keys of the object a path of keys leads to, in order.
    static func keys(_ text: String, _ path: String...) throws -> [String] {
        var node = try #require(JSONText(text)).root
        for key in path {
            guard case .object(let members) = node.kind else { return [] }
            node = try #require(members.first { $0.key == Array(key.utf8) }).value
        }
        guard case .object(let members) = node.kind else { return [] }
        return members.map { String(decoding: $0.key, as: UTF8.self) }
    }
}

/// OpenCode follows the last rule that matches, so a config an earlier
/// version sorted can allow what its owner denied. The backup taken before
/// that still has the order they wrote.
struct OpenCodeRuleOrderTests {
    private typealias Config = ReorderedOpenCodeConfig

    /// Every place OpenCode reads permission rules gets its order back:
    /// `permission` and the older `tools`, for the whole config and in each
    /// agent and mode. Nothing else moves, and no byte outside them changes.
    @Test func theOriginalOrderIsPutBack() throws {
        let sorted = try Config.rewritten()
        #expect(try Config.keys(sorted, "permission", "bash") == ["* --force*", "git *"])
        let restored = try #require(OpenCodeConfigTransform.restoringRuleOrder(sorted, from: Config.original))
        for path in [["permission"], ["permission", "bash"], ["tools"], ["agent", "review", "permission"],
                     ["agent", "review", "tools"], ["mode", "plan", "permission"]] {
            func keys(_ text: String) throws -> [String] {
                switch path.count {
                case 1: try Config.keys(text, path[0])
                case 2: try Config.keys(text, path[0], path[1])
                default: try Config.keys(text, path[0], path[1], path[2])
                }
            }
            #expect(try keys(restored) == keys(Config.original), "\(path)")
            #expect(try keys(restored) != keys(sorted), "\(path)")
        }
        #expect(try Config.keys(restored) == Config.keys(sorted))
        #expect(try Config.keys(restored, "provider") == ["a", "z"])
        // Only moved: the same lines but for the commas that end them, and
        // the same config, plugin and all.
        func lines(_ text: String) -> [String] {
            text.components(separatedBy: "\n").map { $0.hasSuffix(",") ? String($0.dropLast()) : $0 }.sorted()
        }
        #expect(lines(restored) == lines(sorted))
        #expect(restored.utf8.count == sorted.utf8.count)
        #expect(OpenCodeConfigTransform.isInstalled(restored))
        #expect(OpenCodeConfigTransform.restoringRuleOrder(restored, from: Config.original) == nil)
    }

    /// Rules edited since stay edited. One that is new keeps its place
    /// among the rest, one that changed keeps what it says, and one that
    /// was taken out does not come back.
    @Test func laterEditsAreKept() throws {
        let original = #"{"permission": {"bash": {"git *": "allow", "* --force*": "deny", "npm *": "ask", "* rm*": "deny"}}}"#
        let now = #"{"permission": {"edit": "ask", "bash": {"* --force*": "ask", "* rm*": "deny", "ls": "allow", "git *": "allow"}}}"#
        #expect(OpenCodeConfigTransform.restoringRuleOrder(now, from: original)
            == #"{"permission": {"edit": "ask", "bash": {"git *": "allow", "* --force*": "ask", "ls": "allow", "* rm*": "deny"}}}"#)
    }

    /// Nothing to say when the order is the same, when no rule is shared,
    /// or when only something that is not a rule was moved.
    @Test func anOrderThatAgreesIsLeftAlone() throws {
        let rules = #"{"permission": {"bash": {"b": "allow", "a": "deny"}}, "model": "m"}"#
        for (now, before) in [
            (rules, rules),
            ("{\n  \"model\": \"m\",\n  \"permission\": { \"bash\": {\n\"b\": \"allow\", \"new\": \"ask\", \"a\": \"deny\" } }\n}", rules),
            (rules, #"{"permission": "allow"}"#), (#"{"permission": "allow"}"#, rules),
            (rules, #"{"permission": {"bash": {"c": "allow", "d": "deny"}}}"#), (rules, "{}"), ("{}", rules), ("", rules),
            (#"{"provider": {"a": 1, "b": 2}}"#, #"{"provider": {"b": 2, "a": 1}}"#),
            // Neither of these says one order.
            (rules, "// mine\n" + #"{"permission": {"bash": {"a": "deny", "b": "allow"}}}"#), (rules, "not json"),
            (rules, #"{"permission": {"bash": {"a": "deny", "b": "allow", "a": "ask"}}}"#),
        ] {
            #expect(OpenCodeConfigTransform.restoringRuleOrder(now, from: before) == nil, "\(now) after \(before)")
        }
    }

    /// Any shuffle of any rules comes back, whatever is nested or spaced
    /// how, and only the rules move.
    @Test func anyShuffleComesBack() throws {
        var random = SeededRandom(state: 7)
        for _ in 0..<200 {
            let patterns = (0..<Int.random(in: 2...6, using: &random)).map { "\"p\($0) \u{E9}*\\\"\"" }
            func rules(_ order: [String], _ gap: String) -> String {
                "{\"x\": [1, {}],\(gap)\"permission\": {" + order.map { "\(gap)\($0):\(gap)\"\($0.count)\"" }
                    .joined(separator: ",") + "\(gap)}}\n"
            }
            let before = rules(patterns, " ")
            let shuffled = patterns.shuffled(using: &random)
            let restored = OpenCodeConfigTransform.restoringRuleOrder(rules(shuffled, "\n\t"), from: before)
            #expect(restored == (shuffled == patterns ? nil : rules(patterns, "\n\t")))
        }
    }
}

struct BridgeFamilyTransformTests {
    let claudeRemote = "/root/.swarmbar/swarmbar-remote-hook.sh"
    let claudeLocal = "/Users/x/Library/Application Support/SwarmBar/swarmbar-hook.sh"
    let kimiRemote = "/home/u/.swarmbar/swarmbar-remote-kimi-hook.sh"
    let kimiLocal = "/Users/x/Library/Application Support/SwarmBar/swarmbar-kimi-hook.sh"

    private func both() throws -> String {
        let local = try ClaudeHookTransform.install("{}", scriptPath: claudeLocal)
        return try ClaudeHookTransform.install(local, scriptPath: claudeRemote, family: .remote)
    }

    @Test func familyPredicate() {
        #expect(BridgeFamily.remote.owns("bash '/root/.swarmbar/swarmbar-remote-hook.sh' Stop"))
        #expect(!BridgeFamily.local.owns("bash '/root/.swarmbar/swarmbar-remote-hook.sh' Stop"))
        #expect(BridgeFamily.local.owns("bash '/a/swarmbar-hook.sh' Stop"))
        #expect(!BridgeFamily.remote.owns("bash '/a/swarmbar-hook.sh' Stop"))
    }

    @Test func localUninstallKeepsRemoteClaudeEntries() throws {
        let out = try ClaudeHookTransform.uninstall(try both())
        #expect(!ClaudeHookTransform.isInstalled(out))
        #expect(ClaudeHookTransform.isInstalled(out, family: .remote))
        #expect(out.contains("swarmbar-remote-hook.sh' PermissionRequest"))
    }

    @Test func remoteUninstallKeepsLocalClaudeEntries() throws {
        let out = try ClaudeHookTransform.uninstall(try both(), family: .remote)
        #expect(ClaudeHookTransform.isInstalled(out))
        #expect(!ClaudeHookTransform.isInstalled(out, family: .remote))
        #expect(!out.contains("swarmbar-remote"))
    }

    @Test func bothFamiliesCoexistInOneSettingsFile() throws {
        let out = try both()
        let data = try #require(out.data(using: .utf8))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: [[String: Any]]])
        let commands = hooks.values.flatMap { $0 }.flatMap { ($0["hooks"] as? [[String: Any]] ?? []) }
            .compactMap { $0["command"] as? String }
        #expect(commands.count == 8)
        #expect(commands.filter(BridgeFamily.local.owns).count == 4)
        #expect(commands.filter(BridgeFamily.remote.owns).count == 4)
    }

    @Test func localInstallDoesNotReportRemoteOnly() throws {
        let remoteOnly = try ClaudeHookTransform.install("{}", scriptPath: claudeRemote, family: .remote)
        #expect(!ClaudeHookTransform.isInstalled(remoteOnly))
    }

    @Test func remoteTomlBlockUsesItsOwnMarkers() {
        let out = TomlHooksTransform.install("", scriptPath: kimiRemote, family: .remote)
        #expect(out.contains("# >>> SwarmBar remote hooks >>>"))
        #expect(out.contains("# <<< SwarmBar remote hooks <<<"))
        #expect(!out.contains(TomlHooksTransform.beginMarker))
        #expect(out.contains("command = \"'\(kimiRemote)' Stop\""))
        #expect(TomlHooksTransform.isInstalled(out, family: .remote))
        #expect(!TomlHooksTransform.isInstalled(out))
        let removed = TomlHooksTransform.uninstall(out, family: .remote)
        #expect(!removed.contains("[[hooks]]"))
    }

    @Test func localTomlSweepSparesRemoteBlock() {
        let manual = """
        [[hooks]]
        event = "Stop"
        command = "/x/swarmbar-kimi-hook.sh Stop"
        """
        let remote = TomlHooksTransform.install(manual, scriptPath: kimiRemote, family: .remote)
        let local = TomlHooksTransform.uninstall(remote)
        #expect(!local.contains("/x/swarmbar-kimi-hook.sh"))
        #expect(local.contains("# >>> SwarmBar remote hooks >>>"))
        #expect(local.contains("swarmbar-remote-kimi-hook.sh"))
        let reverse = TomlHooksTransform.uninstall(
            TomlHooksTransform.install(manual, scriptPath: kimiLocal), family: .remote)
        #expect(reverse.contains("swarmbar-kimi-hook.sh"))
    }

    @Test func tomlEventsCanBeNarrowed() {
        let out = TomlHooksTransform.install(
            "", scriptPath: kimiRemote, family: .remote,
            events: [("PermissionRequest", nil), ("Stop", 10)])
        #expect(out.components(separatedBy: "[[hooks]]").count - 1 == 2)
        #expect(out.contains("event = \"PermissionRequest\""))
        #expect(out.contains("event = \"Stop\""))
        #expect(!out.contains("PreToolUse"))
    }

    @Test func openCodeFamiliesCoexist() throws {
        let local = try OpenCodeConfigTransform.install(
            "{}", pluginSpec: "file:///Users/x/plugins/swarmbar.js")
        let both = try OpenCodeConfigTransform.install(
            local, pluginSpec: "file:///home/u/.config/opencode/plugins/swarmbar-remote.js", family: .remote)
        #expect(both.contains("plugins/swarmbar.js"))
        #expect(both.contains("swarmbar-remote.js"))
        let noLocal = try OpenCodeConfigTransform.uninstall(both)
        #expect(!OpenCodeConfigTransform.isInstalled(noLocal))
        #expect(OpenCodeConfigTransform.isInstalled(noLocal, family: .remote))
        let noRemote = try OpenCodeConfigTransform.uninstall(both, family: .remote)
        #expect(OpenCodeConfigTransform.isInstalled(noRemote))
        #expect(!noRemote.contains("swarmbar-remote"))
    }

    @Test func jsonWithoutHooksReadsNotInstalled() {
        let json = "{\"permissions\": {\"allow\": [\"Read(//Users/x/.swarmbar/**)\"]}}"
        #expect(!ClaudeHookTransform.isInstalled(json))
        #expect(!ClaudeHookTransform.isInstalled(json, family: .remote))
    }

    @Test func unparseableJSONFallsBackToScriptNames() {
        let text = "not json bash /x/swarmbar-hook.sh Stop"
        #expect(ClaudeHookTransform.isInstalled(text))
        #expect(!ClaudeHookTransform.isInstalled(text, family: .remote))
    }

    @Test func unclosedLocalMarkerSparesRemoteBlock() {
        let remote = TomlHooksTransform.install("", scriptPath: kimiRemote, family: .remote)
        let text = TomlHooksTransform.beginMarker + "\n[[hooks]]\nevent = \"Stop\"\ncommand = \"/x/swarmbar-kimi-hook.sh Stop\"\n\n" + remote
        let out = TomlHooksTransform.uninstall(text)
        #expect(out.contains("swarmbar-remote-kimi-hook.sh"))
        #expect(!out.contains("/x/swarmbar-kimi-hook.sh"))
    }

    @Test func emptyEventsWritesNoBlock() {
        let out = TomlHooksTransform.install("a = 1", scriptPath: kimiRemote, family: .remote, events: [])
        #expect(!out.contains("SwarmBar"))
        #expect(!TomlHooksTransform.isInstalled(out, family: .remote))
    }

    @Test func remoteFirstThenLocalThenLocalUninstall() {
        let r = TomlHooksTransform.install("", scriptPath: kimiRemote, family: .remote)
        let both = TomlHooksTransform.install(r, scriptPath: kimiLocal)
        #expect(TomlHooksTransform.isInstalled(both))
        #expect(TomlHooksTransform.isInstalled(both, family: .remote))
        let out = TomlHooksTransform.uninstall(both)
        #expect(!TomlHooksTransform.isInstalled(out))
        #expect(TomlHooksTransform.isInstalled(out, family: .remote))
        #expect(out.components(separatedBy: "[[hooks]]").count - 1 == TomlHooksTransform.events.count)
    }

    @Test func indentedMarkersAreRecognised() {
        let text = "  " + TomlHooksTransform.remoteBeginMarker + "\n[[hooks]]\nevent = \"Stop\"\ncommand = \"" + kimiRemote + " Stop\"\n  " + TomlHooksTransform.remoteEndMarker + "\n"
        #expect(TomlHooksTransform.isInstalled(text, family: .remote))
        #expect(!TomlHooksTransform.uninstall(text, family: .remote).contains("[[hooks]]"))
    }

    @Test func unmarkedRemoteTableSweptOnlyByRemote() {
        let text = "[[hooks]]\nevent = \"Stop\"\ncommand = \"" + kimiRemote + " Stop\"\n"
        #expect(TomlHooksTransform.isInstalled(text, family: .remote))
        #expect(!TomlHooksTransform.isInstalled(text))
        #expect(TomlHooksTransform.uninstall(text).contains("swarmbar-remote"))
        #expect(!TomlHooksTransform.uninstall(text, family: .remote).contains("swarmbar-remote"))
    }
}

/// Kimi and BearCode print a UserPromptSubmit hook's stdout into the
/// transcript (and hand it to the model as context), so the bridge's echoed
/// "{}" showed up under every prompt. The fixed script only reaches users if
/// the copy already installed in Application Support is refreshed.
struct BridgeScriptRefreshTests {
    @Test func anOutdatedInstalledScriptIsReplaced() {
        #expect(IntegrationManager.refreshedScript(installed: "old", bundled: "new") == "new")
    }

    @Test func aCurrentScriptIsLeftAlone() {
        #expect(IntegrationManager.refreshedScript(installed: "same", bundled: "same") == nil)
    }

    /// Never install on the user's behalf: no copy means the bridge was
    /// never switched on, and creating one would be an opt-in they did not make.
    @Test func aMissingScriptIsNotCreated() {
        #expect(IntegrationManager.refreshedScript(installed: nil, bundled: "new") == nil)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("script-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    /// A plugin linked into a checkout stays a link, and what it points to
    /// is not written: the atomic write used to swap the link for a copy.
    @Test func aLinkedScriptIsLeftAlone() throws {
        let dir = try tempDir()
        let target = dir.appendingPathComponent("checkout.js")
        try "old".write(to: target, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("swarmbar.js")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(IntegrationManager.refreshScript(at: link, bundled: "new") == .leftLinked)
        let type = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
        #expect(try String(contentsOf: target, encoding: .utf8) == "old")
    }

    /// The file keeps its mode: the plugin is not a program and was
    /// installed 0644, while the bridge scripts were installed 0755.
    @Test func aRefreshedScriptKeepsItsMode() throws {
        let dir = try tempDir()
        for wanted in [0o644, 0o755] {
            let file = dir.appendingPathComponent("script-\(wanted)")
            try "old".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: wanted], ofItemAtPath: file.path)
            #expect(IntegrationManager.refreshScript(at: file, bundled: "new") == .refreshed)
            #expect(try String(contentsOf: file, encoding: .utf8) == "new")
            #expect(try mode(file) == wanted)
            #expect(IntegrationManager.refreshScript(at: file, bundled: "new") == .current)
        }
        let missing = dir.appendingPathComponent("missing")
        #expect(IntegrationManager.refreshScript(at: missing, bundled: "new") == .absent)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// The Kimi family never needs SwarmBar's reply: every event is
    /// fire-and-forget and approvals go through the terminal.
    @Test func theKimiBridgePrintsNothing() throws {
        let url = try #require(Bundle.main.url(forResource: "swarmbar-kimi-hook", withExtension: "sh"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let curl = try #require(script.components(separatedBy: "curl ").last)
        #expect(curl.contains(">/dev/null") || curl.contains("> /dev/null"))
    }
}


struct ShellQuotingTests {
    /// Every U+0027 becomes '\'' whatever scalars sit beside it.
    @Test func everyQuoteIsEscapedWhateverSitsBesideIt() {
        for input in ["e'\u{0301}; id;#", "\u{0600}'; id", "'\u{200D}; id", "a'b", "''", "plain"] {
            var expected: [Unicode.Scalar] = ["'"]
            for scalar in input.unicodeScalars {
                expected += scalar == "'" ? ["'", "\\", "'", "'"] : [scalar]
            }
            expected.append("'")
            #expect(Array(shellQuoted(input).unicodeScalars) == expected, "\(input)")
        }
    }

    /// The shell reads the quoted text back as exactly one word, the input.
    @Test func shellReadsItBackAsOneWord() throws {
        for input in ["e'\u{0301}; id;#", "\u{0600}'x", "'\u{200D}x", "a b'c\"d$e`f`\\g"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "set -- \(shellQuoted(input)); printf '%s|%s' \"$#\" \"$1\""]
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(text == "1|" + input, "\(input)")
        }
    }
}
