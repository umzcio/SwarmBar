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

    /// A host decides how deep its text goes. As deep as JSON is taken here,
    /// reading one ran off the end of any stack but the main thread's, this
    /// test's included.
    @Test func nestingPastAnyRealConfigIsRefused() throws {
        func nested(_ levels: Int) -> String {
            String(repeating: "{\"a\":", count: levels) + "1" + String(repeating: "}", count: levels)
        }
        let deepest = nested(JSONText.maxDepth)
        let installed = try OpenCodeConfigTransform.install(deepest, pluginSpec: "file:///x/swarmbar.js")
        #expect(try OpenCodeConfigTransform.uninstall(installed) == deepest)
        for levels in [JSONText.maxDepth + 1, 510] {
            #expect(throws: IntegrationTransformError.self, "\(levels)") {
                _ = try OpenCodeConfigTransform.install(nested(levels), pluginSpec: "file:///x/swarmbar.js")
            }
        }
    }

    /// Paths go in as JSON writes them, whatever they hold.
    @Test func thePathIsEscaped() throws {
        let spec = "file:///Users/a \"b\"\\c\u{E9}/swarmbar.js"
        let installed = try OpenCodeConfigTransform.install(#"{"a": 1}"#, pluginSpec: spec)
        #expect(try names(installed) == [spec])
        #expect(try OpenCodeConfigTransform.uninstall(installed) == #"{"a": 1}"#)
    }
}

/// Text a host could send for a config that is small, and valid, and once
/// took far longer to go through than its size would say.
enum HostileText {
    /// Keys of 39 bytes that all have one hash in Foundation. It adds up
    /// each character times a power of 257, so taking one from a character
    /// and adding 257 to the next changes nothing.
    static func keysOfOneHash(_ count: Int) -> [String] {
        (0..<count).map { number in
            String(String.UnicodeScalarView((0..<13).flatMap { bit -> [Unicode.Scalar] in
                number >> bit & 1 == 0 ? ["b", "0"] : ["a", "\u{131}"]
            }))
        }
    }

    /// As many keys, as long, that have nothing in common.
    static func plainKeys(_ count: Int) -> [String] {
        (0..<count).map { "\u{e9}key-\($0 &* 7_919 % 100_003)-of-some-length-or-other".prefix(38).description }
    }

    /// Combining marks in an order that has to be put right.
    static func marks(_ count: Int) -> String {
        let marks: [Unicode.Scalar] = ["\u{301}", "\u{316}", "\u{327}", "\u{345}", "\u{334}", "\u{31B}", "\u{35C}"]
        return String(String.UnicodeScalarView((0..<count).map { marks[$0 * 3 % marks.count] }))
    }

    static func object(_ keys: [String]) -> String {
        "{" + keys.map { "\"\($0)\":\"ask\"" }.joined(separator: ",") + "}"
    }
}

/// A file read for where its values are and the order of its keys. What
/// counts as JSON, and what it says, is still for JSONSerialization to say.
struct JSONTextTests {
    /// What JSONSerialization makes of a whole text, its objects as objects,
    /// where it could write that back.
    private func reference(_ text: String) -> NSDictionary? {
        let trimmed = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return (try? JSONSerialization.jsonObject(with: trimmed) as? NSDictionary).flatMap {
            JSONSerialization.isValidJSONObject($0) ? $0 : nil
        }
    }

    private func expectAgreement(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
        let expected = reference(text), read = JSONText(text)
        #expect((read == nil) == (expected == nil), "\(text.debugDescription)", sourceLocation: sourceLocation)
        #expect(read?.object as NSDictionary? == expected, "\(text.debugDescription)", sourceLocation: sourceLocation)
        return expected != nil
    }

    /// It is only ever shown lists, and yet it is asked the same: every text
    /// it reads as an object is read, with the same in it, and no other is.
    @Test func whatIsReadIsWhatJSONSerializationReads() {
        for text in ["[{}]", "[{\"a\": 1}]", "{}{}", "{} x", "x {}", "\"{\"", "\"a\" {}", "{\"a\": 1,}", "{\"a\": [1, ], }", "{,}", "[,]",
                     "{\"a\": 1 \"b\": 2}", "{\"a\" 1}", "{\"a\", 1}", "{\"a\": \"b\": 1}", "{1: 2}", "{\"a\": 1:2}", "{\"a\"}", "{\"a\":}",
                     "{\"a\": {}}}", "{\"a\": [}]", "{\"a\": [1}", "{\"a\": {\"b\": 1]}", "{", "}", "", "\u{A0}{}\u{2028}", "\u{FEFF}{}",
                     "\u{FEFF} {}", " \u{FEFF}{}", "{\"\\ud800\": 1}", "{\"\\ud83d\\ude00\": \"\\u00e9\"}", "{\"a\": \"\\x\"}", "{\"a\\\": 1}",
                     "{\"a\": tru}", "{\"a\": tru{e}", "{\"a\": 01}", "{\"a\": -}", "{\"a\": 1e400}", "{\"a\": 1.0, \"b\": 12345678901234567890}",
                     "{\"a\": \"tab\there\"}", "{\"a\": 1, \"b\": 0, \"a\": 2}", "{\"a\": {\"b\": 1, \"b\": {}}}", "// x\n{}", "{\"a\": /**/ 1}"] {
            _ = expectAgreement(text)
        }
        var random = SeededRandom(state: 77)
        let pieces = ["{", "}", "[", "]", ":", ",", "\"", "\\", "/", " ", "\n", "t", "1", "-", ".", "é", "\"k0a\"", "null", "{}"]
        var seen = (read: 0, refused: 0)
        for _ in 0..<3_000 {
            var text = Array(MadeUpJSON.config(using: &random).unicodeScalars)
            for _ in 0..<Int.random(in: 0...2, using: &random) {
                let at = Int.random(in: 0...text.count, using: &random)
                let end = min(at + Int.random(in: 0...1, using: &random), text.count)
                text.replaceSubrange(at..<end, with: Bool.random(using: &random)
                    ? [] : Array(pieces.randomElement(using: &random)!.unicodeScalars))
            }
            if expectAgreement(String(String.UnicodeScalarView(text))) { seen.read += 1 } else { seen.refused += 1 }
        }
        #expect(min(seen.read, seen.refused) > 800, "\(seen)")
        // It leaves out a U+FEFF that a string opens with. A key keeps it.
        let marked = "{\"\u{FEFF}a\": 1, \"a\": 2}"
        #expect(reference(marked) == ["a": 1])
        #expect(JSONText(marked)?.object as NSDictionary? == ["\u{FEFF}a": 1, "a": 2])
    }

    /// It takes other encodings too, by the zeros in them. Such a text is no
    /// config, and nothing here would know where its values are.
    @Test func aTextInAnotherEncodingIsNotRead() {
        let wide = "{\"a\": 1}".unicodeScalars.map { "\($0)\0" }.joined()
        #expect(reference(wide) == ["a": 1])
        #expect(JSONText(wide) == nil)
        #expect(throws: IntegrationTransformError.self) { try ClaudeHookTransform.install(wide, scriptPath: "/x/swarmbar-hook.sh") }
    }

    /// The most the helper sends of a config, and so the most a host's can be.
    @Test func aTextIsReadUpToTheHelpersOwnLimit() throws {
        let helper = String(decoding: try #require(HelperInstaller.bundledHelper), as: UTF8.self)
        #expect(helper.contains("\nCONFIG_TEXT_MAX = 256 * 1024\n"))
        #expect(JSONText.maxBytes == 256 * 1024)
        let most = "{\"a\": \"" + String(repeating: "x", count: JSONText.maxBytes - 9) + "\"}"
        #expect(JSONText(most)?.members.count == 1)
        #expect(JSONText(most + " ") == nil)
    }

    /// It reads a number far enough below zero as minus infinity. To write
    /// that back it raises an exception, which ended the app: one in the
    /// settings of any account on a host, each time a plan was made for it.
    @Test func aNumberThatCantBeWrittenBackIsRefused() throws {
        let hook = "/x/.swarmbar/swarmbar-remote-hook.sh", plugin = "file:///x/swarmbar-remote.js"
        let hooked = try ClaudeHookTransform.install("{}\n", scriptPath: hook, family: .remote)
        let sorted = try ReorderedOpenCodeConfig.rewritten("{}\n", plugins: [plugin])
        for number in ["-1e400", "-2807062.359E+358", "-7e326"] {
            let read = try JSONSerialization.jsonObject(with: Data("[\(number)]".utf8)) as? [Double]
            try #require(read == [-.infinity], "\(number)")
            let long = "\"long\": \"\(String(repeating: "x", count: JSONText.maxBytes))\", "
            for text in ["{\"a\": \(number)}", "{\"a\": [{\"b\": [\(number)]}], \"hooks\": {}}", "{\(long)\"a\": \(number)}"] {
                try #require(JSONText(text) == nil, "\(number)")
                #expect(throws: IntegrationTransformError.self) {
                    try ClaudeHookTransform.install(text, scriptPath: hook, family: .remote)
                }
                #expect(throws: IntegrationTransformError.self) { try ClaudeHookTransform.uninstall(text, family: .remote) }
                // One in the backup alone leaves that out of it.
                #expect(try ClaudeHookTransform.undo(hooked, backup: text, family: .remote) == "{\n\n}\n")
                #expect(try OpenCodeConfigTransform.undo(
                    OpenCodeConfig(sorted), backup: OpenCodeConfig(text), family: .remote)
                    == OpenCodeConfigTransform.uninstall(sorted, family: .remote))
            }
        }
        // The largest there is on either side is a number like any other.
        let most = "{\"a\": [-1.7976931348623157e308, 1.7976931348623157e308, -0.0, 1e-400]}"
        #expect(try ClaudeHookTransform.install(most, scriptPath: hook).contains("-1.7976931348623157e+308"))
    }

    /// Two keys that are one to Swift and two to whatever reads the file
    /// were made one, and the value of the other was gone from the file.
    @Test func twoKeysSwiftCallsEqualAreNeverMadeOne() throws {
        let text = "{\"env\": {\"\u{E9}\": \"1\", \"e\u{301}\": \"2\"}}"
        let json = try #require(JSONText(text))
        #expect(json.object == nil)
        #expect(throws: IntegrationTransformError.self) { try ClaudeHookTransform.install(text, scriptPath: "/x/swarmbar-hook.sh") }
        // An OpenCode config is written back as it was, both of them in it.
        let installed = try OpenCodeConfigTransform.install(text, pluginSpec: "/x/swarmbar.js")
        #expect(installed.utf8.starts(with: text.dropLast().utf8))
    }

    /// An undo gives the backup back where nothing but SwarmBar's entries
    /// changed since it was taken. To Swift a key with its accent written in
    /// another way is the same key, and to whatever reads the file it isn't.
    @Test func anUndoKeepsWhateverChangedSinceTheBackup() throws {
        func undone(_ now: String, _ backup: String) throws -> String? {
            let installed = try ClaudeHookTransform.install(now, scriptPath: "/x/swarmbar-remote-hook.sh", family: .remote)
            return try ClaudeHookTransform.undo(installed, backup: backup, family: .remote)
        }
        let backup = "{ \"\u{E9}\": 1, \"env\": {\"\u{E9}\": \"\u{E9}\"}, \"list\": [\"\u{E9}\", {\"\u{E9}\": 1.0}] }"
        for same in [backup, "{\"list\":[\"\u{E9}\",{\"\u{E9}\":1}],\"env\":{\"\\u00e9\":\"\u{E9}\"},\"\u{E9}\":1}"] {
            let left = try #require(try undone(same, backup))
            #expect(left.utf8.elementsEqual(backup.utf8), "\(same)")
        }
        let accents = backup.ranges(of: "\u{E9}")
        #expect(accents.count == 5)
        for accent in accents {
            let now = backup.replacingCharacters(in: accent, with: "e\u{301}")
            let left = try #require(try undone(now, backup))
            #expect(!left.utf8.elementsEqual(backup.utf8) && left.utf8.count > backup.utf8.count, "\(left)")
            #expect(left.unicodeScalars.count { $0 == "\u{301}" } == 1 && left.unicodeScalars.count { $0 == "\u{E9}" } == 4)
        }
        // So is anything else, wherever it is.
        for (old, new) in [("1,", "2,"), ("\"list\"", "\"List\""), ("[\"", "[0, \""), ("1.0}", "1.0, \"b\": {}}"), ("1.0}", "1.0}, []"),
                           ("{\"\u{E9}\": 1.0}", "{}"), ("{\"\u{E9}\": 1.0}", "[\"\u{E9}\", 1.0]"), ("1, \"env\"", "[], \"env\"")] {
            let now = backup.replacing(old, with: new)
            try #require(now != backup && JSONText(now) != nil, "\(now)")
            #expect(try undone(now, backup)?.utf8.elementsEqual(backup.utf8) == false, "\(now)")
        }
    }

    /// Claude's settings come out of an install and an uninstall as they did
    /// when JSONSerialization read them whole, to the byte.
    @Test func settingsAreWrittenAsTheyAlwaysWere() throws {
        func written(_ text: String, _ change: (inout [String: Any]) -> Void) throws -> String {
            var root = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            change(&root)
            let data = try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        let script = "/x/.swarmbar/swarmbar-remote-hook.sh"
        let theirs = "{\"matcher\": \"\", \"hooks\": [{\"type\": \"command\", \"command\": \"say done\", \"timeout\": 1.50}]}"
        var random = SeededRandom(state: 5)
        for round in 0..<400 {
            let made = MadeUpJSON.config(using: &random)
            let hooks = round % 2 == 0 ? "" : ", \"hooks\": {\"Stop\": [\(theirs)], \"Other\": [\(theirs), 7]}"
            let text = "{\"numbers\": [1.0, 0.1, 1e3, 12345678901234567890, true, null, \"\\/\\u00e9\"], \"made\": \(made)\(hooks)}"
            let installed = try ClaudeHookTransform.install(text, scriptPath: script, family: .remote)
            #expect(try installed == written(text) { root in
                var hooks = root["hooks"] as? [String: Any] ?? [:]
                for (event, timeout) in ClaudeHookTransform.events {
                    let ours: [String: Any] = ["type": "command", "command": "bash '\(script)' \(event)", "timeout": timeout]
                    hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + [["hooks": [ours]]]
                }
                root["hooks"] = hooks
            })
            #expect(ClaudeHookTransform.isInstalled(installed, family: .remote))
            #expect(try ClaudeHookTransform.uninstall(installed, family: .remote) == written(text) { _ in })
        }
    }

    /// A host's config is held to the helper's limit where the reply is
    /// read. One on this Mac is its owner's, and may be longer.
    @Test func settingsOnThisMacMayBeLonger() throws {
        let rules = (0..<9_000).map { "\"Bash(npm run thing-\($0) --workspace a)\"" }.joined(separator: ", ")
        let text = "{\"permissions\": {\"allow\": [\(rules)]}}"
        try #require(text.utf8.count > JSONText.maxBytes)
        let installed = try ClaudeHookTransform.install(text, scriptPath: "/x/swarmbar-hook.sh")
        #expect(ClaudeHookTransform.isInstalled(installed))
        #expect(try !ClaudeHookTransform.isInstalled(ClaudeHookTransform.uninstall(installed)))
    }

    /// Keys can be picked so that Foundation's dictionaries put all of them
    /// in one place, where each is compared with every other. No text of
    /// them costs more than one with as many keys that are just keys.
    @Test func keysPickedToCollideCostNoMoreThanAnyOthers() throws {
        let hostile = HostileText.keysOfOneHash(5_000), plain = HostileText.plainKeys(5_000)
        #expect(Set(hostile.map { ($0 as NSString).hash }).count == 1 && Set(hostile).count == 5_000)
        #expect(Set(plain).count == 5_000)
        func cost(_ keys: [String]) throws -> TimeInterval {
            let rules = "{\"permission\": \(HostileText.object(keys))}"
            let backup = "{\"permission\": \(HostileText.object(keys.reversed()))}"
            let env = "{\"env\": \(HostileText.object(keys))}"
            return try processorSeconds {
                #expect(OpenCodeRuleOrder.of(rules, backup: backup) != .unknown)
                #expect(!OpenCodeConfigTransform.isInstalled(rules))
                let hooked = try ClaudeHookTransform.install(env, scriptPath: "/x/swarmbar-remote-hook.sh", family: .remote)
                #expect(try !ClaudeHookTransform.isInstalled(ClaudeHookTransform.uninstall(hooked, family: .remote), family: .remote))
            }
        }
        let fair = try cost(plain), took = try cost(hostile)
        #expect(took <= fair * 2 + 0.1, "\(took) against \(fair)")
    }

    /// A run of combining marks costs the square of its length wherever a
    /// key is looked up or sorted. No key has a long one, however written.
    @Test func aKeyWithALongRunOfMarksIsRefused() throws {
        let marks = HostileText.marks(40_000)
        let escaped = HostileText.marks(1_000).unicodeScalars.map { String(format: "\\u%04x", $0.value) }.joined()
        for key in [marks, "a\(marks)", escaped] {
            let text = "{\"env\": {\"\(key)\": 1, \"b\(key)\": 2}}"
            let took = processorSeconds {
                #expect(JSONText(text) == nil)
                #expect(throws: IntegrationTransformError.self) { try ClaudeHookTransform.install(text, scriptPath: "/x/swarmbar-hook.sh") }
            }
            #expect(took < 0.5, "\(took)")
        }
        // A few to a letter are how some languages are written, and a value
        // is never looked up.
        let vowels = "{\"\u{5E9}\u{5C1}\u{5B0}\u{5BC}\": \"a\(HostileText.marks(200))\"}"
        #expect(JSONText(vowels)?.members.count == 1)
    }

    /// Written back indented, a value takes two bytes for each level it is
    /// down. A quarter of a megabyte a hundred down came to twenty-five.
    @Test func nestingNeverMakesASmallFileALargeOne() throws {
        func nested(_ levels: Int) -> String {
            let around = levels - 1
            let inside = String(repeating: "1,", count: (JSONText.maxBytes - 2 * around - 20) / 2) + "1"
            return "{\"x\": " + String(repeating: "[", count: around) + inside + String(repeating: "]", count: around) + "}"
        }
        let deepest = try ClaudeHookTransform.install(nested(JSONText.maxDepth), scriptPath: "/x/swarmbar-hook.sh")
        #expect(deepest.utf8.count < 40 * JSONText.maxBytes)
        #expect(throws: IntegrationTransformError.self) {
            try ClaudeHookTransform.install(nested(100), scriptPath: "/x/swarmbar-hook.sh")
        }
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
        #expect(manager.openCodeOrderNotice == nil, "there is no backup to go by")

        try Data(ReorderedOpenCodeConfig.original.utf8).write(to: backup)
        manager.refresh()
        #expect(manager.openCodeOrderNotice == "An earlier version of SwarmBar may have sorted the permission rules in "
            + "\(shown(config)), and OpenCode follows the last one that matches.")
        #expect(manager.canRestoreOpenCodeOrder)
        #expect(try data(config) == Data(sorted.utf8))

        manager.restoreOpenCodeOrder()
        #expect(manager.openCodeOrderNotice == nil)
        #expect(!manager.canRestoreOpenCodeOrder)
        #expect(manager.states[.openCode] == .installed)
        #expect(try data(config) == Data(try #require(ReorderedOpenCodeConfig.restored(sorted)).utf8))
        #expect(try data(backup) == Data(ReorderedOpenCodeConfig.original.utf8))
    }

    private func shown(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    /// A deny the person added since, right under the allow it narrows.
    /// "Restore order" once moved the allow behind it. Now nothing is
    /// written, and they hear where to find the order they had.
    @Test func aRuleAddedSinceIsLeftToThePerson() throws {
        let (edited, original) = try ReorderedOpenCodeConfig.withADenyAddedSince()
        #expect(try ReorderedOpenCodeConfig.keys(edited, "permission", "bash")
            == ["* --force*", "docker *", "docker run*", "git *"])
        try Data(edited.utf8).write(to: config)
        try Data(original.utf8).write(to: backup)
        let manager = IntegrationManager(home: home)
        manager.refresh()
        #expect(manager.openCodeOrderNotice == "An earlier version of SwarmBar may have sorted the permission rules in "
            + "\(shown(config)), and OpenCode follows the last one that matches. Put them back by hand, keeping "
            + "what has changed since: \(shown(backup)) has the order from before.")
        #expect(!manager.canRestoreOpenCodeOrder)
        manager.restoreOpenCodeOrder()
        #expect(try data(config) == Data(edited.utf8))
        #expect(manager.openCodeOrderNotice != nil)
    }

    /// The file SwarmBar prefers is the one where comments are normal. One
    /// added to it since the sort is no reason to say nothing, and neither
    /// is a file that cannot be read at all.
    @Test func aConfigThatCannotBeEditedOrReadIsToldAnyway() throws {
        let jsonc = config.deletingPathExtension().appendingPathExtension("jsonc")
        let kept = jsonc.appendingPathExtension("backup-swarmbar")
        try Data(ReorderedOpenCodeConfig.original.utf8).write(to: kept)
        let commented = "// my rules\n" + (try ReorderedOpenCodeConfig.rewritten())
        let manager = IntegrationManager(home: home)
        for (now, byHand) in [(Data(commented.utf8), true), (Data([0x7B, 0xFF, 0x7D]), false), (Data("{".utf8), false)] {
            try now.write(to: jsonc)
            manager.refresh()
            let notice = try #require(manager.openCodeOrderNotice)
            #expect(notice == (byHand
                ? "An earlier version of SwarmBar may have sorted the permission rules in \(shown(jsonc)), and OpenCode "
                    + "follows the last one that matches. Put them back by hand, keeping what has changed since: "
                    + "\(shown(kept)) has the order from before."
                : "SwarmBar can't check whether an earlier version sorted the permission rules in \(shown(jsonc)). "
                    + "OpenCode follows the last one that matches, so compare them with \(shown(kept))."))
            #expect(!manager.canRestoreOpenCodeOrder)
            manager.restoreOpenCodeOrder()
            #expect(try data(jsonc) == now)
        }
        // A backup that cannot be read says nothing about the order either.
        try Data(try ReorderedOpenCodeConfig.rewritten().utf8).write(to: jsonc)
        try Data([0xFF]).write(to: kept)
        manager.refresh()
        #expect(manager.openCodeOrderNotice?.hasPrefix("SwarmBar can't check whether") == true)
        #expect(!manager.canRestoreOpenCodeOrder)
    }

    /// Switched on with this version, which leaves the order alone, so the
    /// move after that is the person's own: nothing to say or to undo.
    @Test func thePersonsOwnMoveIsNotToldAsSwarmBars() throws {
        let deny = #""* --force*": "deny""#, allow = #""git *": "allow""#
        try Data("{\"permission\": {\"bash\": {\(deny), \(allow)}}}\n".utf8).write(to: config)
        let manager = IntegrationManager(home: home)
        manager.setEnabled(.openCode, true)
        #expect(manager.states[.openCode] == .installed)
        let mine = String(decoding: try data(config), as: UTF8.self)
            .replacingOccurrences(of: "\(deny), \(allow)", with: "\(allow), \(deny)")
        try Data(mine.utf8).write(to: config)
        manager.refresh()
        #expect(manager.openCodeOrderNotice == nil)
        manager.restoreOpenCodeOrder()
        #expect(try data(config) == Data(mine.utf8))
        #expect(try ReorderedOpenCodeConfig.keys(mine, "permission", "bash") == ["git *", "* --force*"])
    }

    /// The backup sits beside the file a link leads to, which is the one
    /// written. A second config OpenCode also reads is looked at too, and
    /// one that takes a person does not hold up the other.
    @Test func theOrderIsPutBackThroughALinkAndInEitherConfig() throws {
        let shared = home.appendingPathComponent("dotfiles.json")
        let sorted = try ReorderedOpenCodeConfig.rewritten()
        try Data(sorted.utf8).write(to: shared)
        try Data(ReorderedOpenCodeConfig.original.utf8)
            .write(to: shared.appendingPathExtension("backup-swarmbar"))
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: shared)
        let other = config.deletingPathExtension().appendingPathExtension("jsonc")
        let changed = sorted.replacingOccurrences(of: "\"git *\" : \"allow\"", with: "\"git *\" : \"ask\"")
        try Data(changed.utf8).write(to: other)
        try Data(ReorderedOpenCodeConfig.original.utf8).write(to: other.appendingPathExtension("backup-swarmbar"))

        let manager = IntegrationManager(home: home)
        manager.refresh()
        let both = try #require(manager.openCodeOrderNotice)
        #expect(both.contains("\(shown(shared)), and") && both.contains("\(shown(other)).backup-swarmbar has"))
        #expect(manager.canRestoreOpenCodeOrder)
        manager.restoreOpenCodeOrder()
        #expect(manager.openCodeOrderNotice?.contains(shown(shared)) == false)
        #expect(manager.openCodeOrderNotice?.contains(shown(other)) == true)
        #expect(!manager.canRestoreOpenCodeOrder)
        #expect(try data(shared) == Data(try #require(ReorderedOpenCodeConfig.restored(sorted)).utf8))
        #expect(try data(other) == Data(changed.utf8))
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

    /// A sorted config whose owner has since written a deny right under the
    /// allow it narrows, and the backup.
    static func withADenyAddedSince(
        plugins: [String]? = ["file:///x/plugins/swarmbar.js"]
    ) throws -> (now: String, backup: String) {
        let backup = #"{"permission": {"bash": {"git *": "allow", "* --force*": "deny", "docker *": "allow"}}}"#
        let now = try rewritten(backup, plugins: plugins).replacingOccurrences(
            of: "\"docker *\" : \"allow\",", with: "\"docker *\" : \"allow\",\n      \"docker run*\" : \"deny\",")
        return (now, backup)
    }

    /// The config with its rules in the backup's order, or nil when they
    /// are not to be put back.
    static func restored(_ text: String, _ backup: String = original) -> String? {
        guard case .sorted(let restored) = OpenCodeRuleOrder.of(text, backup: backup) else { return nil }
        return restored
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
        let restored = try #require(Config.restored(sorted))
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
        #expect(OpenCodeRuleOrder.of(restored, backup: Config.original) == .owners)
    }

    /// A `bash` section, and a whole config of just that.
    private func bash(_ rules: String) -> String { "{\"permission\": {\"bash\": {\(rules)}}}" }

    /// A rule written since the sort was put after the ones it overrides
    /// and before the ones that override it. Putting the others back once
    /// moved an allow behind a newer deny, and OpenCode ran what that deny
    /// was there to stop. Where a rule would change sides with another, all
    /// of it is left to the person.
    @Test func aRuleWrittenSinceNeverChangesSides() throws {
        let before = bash(#""*": "ask", "git *": "allow", "npm *": "allow", "* --force*": "deny", "docker *": "allow""#)
        let force = #""*": "ask", "* --force*": "deny""#
        for now in [
            // New, right under the allow it narrows.
            bash(#"\#(force), "docker *": "allow", "docker run*": "deny", "git *": "allow", "npm *": "allow""#),
            // One of the shared rules says something else now.
            bash(#"\#(force), "docker *": "deny", "git *": "allow", "npm *": "allow""#),
            // Two of one rule, of which OpenCode takes the place of the
            // first and the word of the last.
            bash(#"\#(force), "docker *": "allow", "git *": "allow", "npm *": "allow", "git *": "ask""#),
        ] {
            #expect(OpenCodeRuleOrder.of(now, backup: before) == .sorted(restored: nil), "\(now)")
        }
        // New inside a tool's own rules, and it is the tools that move: the
        // catch-all, first since the sort, would end up overriding it.
        let tools = #"{"permission": {"bash": {"git *": "allow"}, "*": "ask"}}"#
        #expect(OpenCodeRuleOrder.of(
            #"{"permission": {"*": "ask", "bash": {"git *": "allow", "git push*": "deny"}}}"#, backup: tools)
            == .sorted(restored: nil))
        // A tool in both places has the one's order and the other's rules
        // in OpenCode 1, so what was written there would move with it.
        func both(_ rules: String, _ tools: String) -> String {
            "{\"permission\": {\"mcp_*\": {\(rules)}}, \"tools\": {\(tools)}}"
        }
        let read = #""read": "ask""#, owners = #""mcp_*": false, "*": true"#, sorted = #""*": true, "mcp_*": false"#
        #expect(OpenCodeRuleOrder.of(both(#"\#(read), "delete": "deny""#, sorted), backup: both(read, owners))
            == .sorted(restored: nil))
        #expect(OpenCodeRuleOrder.of(both(read, sorted), backup: both(read, owners))
            == .sorted(restored: both(read, owners)))
    }

    /// Written before or after all that moves, a rule is no obstacle, and
    /// neither is one taken out: it stays out.
    @Test func otherLaterEditsAreKept() throws {
        let before = bash(#""git *": "allow", "* --force*": "deny", "npm *": "ask", "* rm*": "deny""#)
        for (now, restored) in [
            (bash(#""* --force*": "deny", "* rm*": "deny", "git *": "allow", "npm *": "ask", "git push*": "ask""#),
             bash(#""git *": "allow", "* --force*": "deny", "npm *": "ask", "* rm*": "deny", "git push*": "ask""#)),
            (bash(#""ls": "allow", "* --force*": "deny", "* rm*": "deny", "git *": "allow", "npm *": "ask""#),
             bash(#""ls": "allow", "git *": "allow", "* --force*": "deny", "npm *": "ask", "* rm*": "deny""#)),
            (bash(#""* --force*": "deny", "* rm*": "deny", "git *": "allow""#),
             bash(#""git *": "allow", "* --force*": "deny", "* rm*": "deny""#)),
            // Changed, but in the place among the others it always had.
            (bash(#""* --force*": "deny", "git *": "allow", "npm *": "allow""#),
             bash(#""git *": "allow", "* --force*": "deny", "npm *": "allow""#)),
            // New in a tool that keeps its place while others move.
            (#"{"permission": {"bash": {"* --force*": "deny", "git *": "allow"}, "edit": {"*.env": "deny"}}}"#,
             #"{"permission": {"bash": {"git *": "allow", "* --force*": "deny"}, "edit": {"*.env": "deny"}}}"#),
        ] {
            #expect(OpenCodeRuleOrder.of(now, backup: before) == .sorted(restored: restored), "\(now)")
        }
    }

    /// Nothing to say when the order is the backup's, when no rule is
    /// shared, or when only something that is not a rule was moved.
    @Test func anOrderThatAgreesIsLeftAlone() throws {
        let rules = #"{"permission": {"bash": {"b": "allow", "a": "deny"}}, "model": "m"}"#
        for (now, before) in [
            (rules, rules),
            ("{\n  \"model\": \"m\",\n  \"permission\": { \"bash\": {\n\"b\": \"allow\", \"new\": \"ask\", \"a\": \"deny\" } }\n}", rules),
            (rules, #"{"permission": "allow"}"#), (#"{"permission": "allow"}"#, rules),
            (rules, #"{"permission": {"bash": {"c": "allow", "d": "deny"}}}"#), (rules, "{}"), ("{}", rules), ("", rules),
            (#"{"provider": {"a": 1, "b": 2}}"#, #"{"provider": {"b": 2, "a": 1}}"#),
        ] {
            #expect(OpenCodeRuleOrder.of(now, backup: before) == .owners, "\(now) after \(before)")
        }
    }

    /// An order no sort gives is one a person did, whether or not the file
    /// was ever sorted. Told that SwarmBar had done it, somebody who had
    /// moved a deny behind an allow to make it count was one click away
    /// from taking that back.
    @Test func anOrderAPersonGaveIsTheirs() throws {
        for (now, before) in [
            (bash(#""git *": "allow", "* --force*": "deny""#), bash(#""* --force*": "deny", "git *": "allow""#)),
            (bash(#""b": "ask", "a": "ask", "c": "deny""#), bash(#""c": "deny", "a": "ask", "b": "ask""#)),
        ] {
            #expect(OpenCodeRuleOrder.of(now, backup: before) == .owners, "\(now) after \(before)")
        }
        // Theirs stays as it is where another section is still sorted.
        let before = #"{"permission": {"bash": {"c": "deny", "a": "ask", "b": "ask"}, "edit": {"b": "ask", "a": "deny"}}}"#
        #expect(OpenCodeRuleOrder.of(
            #"{"permission": {"bash": {"b": "ask", "a": "ask", "c": "deny"}, "edit": {"a": "deny", "b": "ask"}}}"#,
            backup: before)
            == .sorted(restored: #"{"permission": {"bash": {"b": "ask", "a": "ask", "c": "deny"}, "edit": {"b": "ask", "a": "deny"}}}"#))
    }

    /// The catch-all put first, where OpenCode wants it, is where a sort
    /// puts it as well. What tells the two apart is the rest of the file:
    /// earlier versions sorted all of it, so while anything outside the
    /// rules has an order of its owner's own, no such version wrote it.
    @Test func aSortedOrderInAFileNeverSortedIsTheirs() throws {
        let rules = #""permission": {"git *": "allow", "*": "ask"}"#
        let moved = #""permission": {"*": "ask", "git *": "allow"}"#
        for rest in [#""theme": "dark", "#, #""provider": {"z": {}, "a": {}}, "#,
                     #""agent": {"b": {"model": "m", "color": "c"}}, "#] {
            #expect(OpenCodeRuleOrder.of("{\(rest)\(moved)}", backup: "{\(rest)\(rules)}") == .owners, "\(rest)")
            let sorted = try Config.rewritten("{\(rest)\(rules)}")
            #expect(Config.restored(sorted, "{\(rest)\(rules)}") != nil, "\(rest)")
        }
        // Nothing here tells them apart, so the person is asked.
        #expect(OpenCodeRuleOrder.of("{\(moved)}", backup: "{\(rules)}") == .sorted(restored: "{\(rules)}"))
    }

    /// JSONSerialization is asked about a few keys at a time, and the whole
    /// of a long list still has to be in its order: one pair out of place,
    /// wherever it is, is an order a person gave.
    @Test func aLongListIsSortedOnlyWhereAllOfItIs() throws {
        func rules(_ keys: [String]) -> String { "{\"permission\": \(HostileText.object(keys))}" }
        let shuffled = (0..<200).map { "rule \($0 * 77 % 200) *" }
        let backup = rules(shuffled)
        let sorted = try Config.keys(Config.rewritten(backup, plugins: nil), "permission")
        #expect(sorted != shuffled && Set(sorted) == Set(shuffled))
        #expect(OpenCodeRuleOrder.of(rules(sorted), backup: backup) == .sorted(restored: backup))
        for place in [0, 1, 61, 62, 63, 64, 65, 125, 126, 127, 189, 197, 198] {
            var moved = sorted
            moved.swapAt(place, place + 1)
            #expect(OpenCodeRuleOrder.of(rules(moved), backup: backup) == .owners, "\(place)")
        }
        // Two keys Swift calls equal are two in there, each in its place.
        let twins = ["e\u{301}", "b", "\u{E9}", "a"]
        let object = NSDictionary(objects: twins.map { _ in "ask" }, forKeys: twins.map { $0 as NSString })
        let data = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        let inOrder = try Config.keys("{\"permission\": \(String(decoding: data, as: UTF8.self))}", "permission")
        #expect(inOrder.count == 4 && inOrder.first == "a")
        guard case .sorted(let restored?) = OpenCodeRuleOrder.of(rules(inOrder), backup: rules(twins)) else {
            Issue.record("the order of \(inOrder) was not taken for a sort's")
            return
        }
        #expect(restored.utf8.elementsEqual(rules(twins).utf8))
    }

    /// Comments are normal in opencode.jsonc, and SwarmBar edits no file
    /// that has them, but it can still look. Somebody who had added one to
    /// a file it had sorted was told nothing, as if the order were right.
    @Test func aCommentedConfigIsToldAndLeftToThePerson() throws {
        let sorted = try Config.rewritten()
        for commented in [
            "// mine\n" + sorted, sorted + "/* the end */",
            sorted.replacingOccurrences(of: "\"bash\" : {", with: "\"bash\" : { // \"shell\" }\n /* \"a\": \"*\\/\", */"),
        ] {
            #expect(JSONText(commented) == nil, "\(commented)")
            #expect(OpenCodeRuleOrder.of(commented, backup: Config.original) == .sorted(restored: nil), "\(commented)")
        }
        #expect(OpenCodeRuleOrder.of("// mine\n" + Config.original, backup: Config.original) == .owners)
        // A comment in the backup is no reason not to go by it.
        #expect(OpenCodeRuleOrder.of(sorted, backup: "/* mine */" + Config.original)
            == .sorted(restored: try #require(Config.restored(sorted))))
    }

    /// Marks inside a string are the string's, and a comment ends where
    /// OpenCode ends it.
    @Test func commentsAreLeftOutAsOpenCodeDoes() {
        for (text, read) in [
            (#"{"a": "https://b", "c\"//": "/* d */"}"#, #"{"a": "https://b", "c\"//": "/* d */"}"#),
            ("{// a \"b\r\n\"c\": 1 // d\n}// e", "{ \r\n\"c\": 1  \n} "),
            ("{/**/\"a\"/* // \n * \" */: 1/*/ 2 */}", "{ \"a\" : 1 }"),
            (#"{"a\\": 1, /* "b"#, #"{"a\\": 1,  "#), ("\"\\", "\"\\"), ("/", "/"), ("", ""),
        ] {
            #expect(JSONText.withoutComments(text) == read, "\(text.debugDescription)")
        }
    }

    /// Could not look is not the same as nothing to say, unless the one
    /// that can be read settles it: a config with no rules, or a backup with
    /// none that a sort would have moved, has no order to lose.
    @Test func aFileThatCannotBeReadIsNotTakenForRight() {
        for unread in [nil, "{", "not json", "[1]", #"{"permission": {env:RULES}}"#] as [String?] {
            let shown = unread ?? "nil"
            #expect(OpenCodeRuleOrder.of(unread, backup: Config.original) == .unknown, "\(shown)")
            #expect(OpenCodeRuleOrder.of(Config.original, backup: unread) == .unknown, "\(shown)")
            #expect(OpenCodeRuleOrder.of(unread, backup: unread) == .unknown, "\(shown)")
            for none in ["{}", "", #"{"theme": "t", "model": "m"}"#] {
                #expect(OpenCodeRuleOrder.of(unread, backup: none) == .owners, "\(shown) after \(none)")
                #expect(OpenCodeRuleOrder.of(none, backup: unread) == .owners, "\(none) after \(shown)")
            }
            #expect(OpenCodeRuleOrder.of(unread, backup: bash(#""*": "ask", "git *": "allow""#)) == .owners, "\(shown)")
        }
    }

    /// Made-up rules, sorted and then edited, from a fixed seed. Whatever is
    /// put back has the backup's order and every rule written since with
    /// the same ones before it as when it was written, worked out here the
    /// slow way. What is left to a person is only what cannot have both.
    @Test func whatIsPutBackKeepsEveryRuleWrittenSinceInItsPlace() throws {
        var random = SeededRandom(state: 41)
        var seen = (restored: 0, byHand: 0, owners: 0)
        for _ in 0..<1500 {
            let before = MadeUpRules.random(using: &random)
            var now = try MadeUpRules(Config.rewritten(before.text))
            for _ in 0..<Int.random(in: 0...2, using: &random) { now.edit(using: &random) }
            let target = now.inOrder(of: before)
            let shown = "\(now.text) after \(before.text)"
            switch OpenCodeRuleOrder.of(now.text, backup: before.text) {
            case .owners:
                #expect(target == now, "\(shown)")
                seen.owners += 1
            case .sorted(let restored?):
                #expect(try MadeUpRules(restored) == target && target != now, "\(shown) became \(restored)")
                #expect(target.keepsNewRules(of: now, since: before), "\(shown) became \(restored)")
                seen.restored += 1
            case .sorted(nil):
                #expect(target != now && !target.keepsNewRules(of: now, since: before), "\(shown)")
                seen.byHand += 1
            case .unknown:
                Issue.record("\(shown) was not read")
            }
        }
        #expect(min(seen.restored, seen.byHand, seen.owners) > 100, "\(seen)")
    }
}

/// The `permission` section of a config as its rules in order, made up.
struct MadeUpRules: Equatable {
    struct Tool: Equatable {
        var name: String
        var rules: [Rule]
    }

    struct Rule: Equatable, Hashable {
        var pattern: String
        var action: String
    }

    private static let actions = ["allow", "ask", "deny"]
    var tools: [Tool] = []

    init(tools: [Tool]) { self.tools = tools }

    init(_ text: String) throws {
        let config = try #require(JSONText(text))
        let permission = try #require(config.members.first { $0.key == Array("permission".utf8) })
        guard case .object(let members) = permission.value.kind else { return }
        tools = try members.map { tool in
            guard case .object(let rules) = tool.value.kind else { throw CocoaError(.coderInvalidValue) }
            return Tool(name: String(decoding: tool.key, as: UTF8.self), rules: try rules.map {
                Rule(pattern: String(decoding: $0.key, as: UTF8.self), action: try #require(config.string($0.value)))
            })
        }
    }

    static func random(using random: inout SeededRandom) -> MadeUpRules {
        let names = ["*", "bash", "edit", "mcp_*"].shuffled(using: &random)
        return MadeUpRules(tools: names.prefix(Int.random(in: 1...3, using: &random)).map { name in
            let patterns = ["*", "git *", "* --force*", "npm *", "a10", "a9"].shuffled(using: &random)
            return Tool(name: name, rules: patterns.prefix(Int.random(in: 1...4, using: &random)).map {
                Rule(pattern: $0, action: actions.randomElement(using: &random)!)
            })
        })
    }

    var text: String {
        "{\"permission\": {" + tools.map { tool in
            "\"\(tool.name)\": {" + tool.rules.map { "\"\($0.pattern)\": \"\($0.action)\"" }.joined(separator: ", ") + "}"
        }.joined(separator: ", ") + "}}"
    }

    /// One thing a person does to the file: a rule or a tool added
    /// somewhere, a rule's action changed, or a rule taken out.
    mutating func edit(using random: inout SeededRandom) {
        let tool = tools.indices.randomElement(using: &random)!
        let action = Self.actions.randomElement(using: &random)!
        switch Int.random(in: 0..<5, using: &random) {
        case 0, 1:
            let rule = Rule(pattern: "new \(Int.random(in: 0..<1_000_000, using: &random))", action: action)
            tools[tool].rules.insert(rule, at: Int.random(in: 0...tools[tool].rules.count, using: &random))
        case 2:
            let new = Tool(name: "tool \(Int.random(in: 0..<1_000_000, using: &random))",
                           rules: [Rule(pattern: "*", action: action)])
            tools.insert(new, at: Int.random(in: 0...tools.count, using: &random))
        case 3:
            tools[tool].rules[tools[tool].rules.indices.randomElement(using: &random)!].action = action
        default:
            guard tools[tool].rules.count > 1 else { return }
            tools[tool].rules.remove(at: tools[tool].rules.indices.randomElement(using: &random)!)
        }
    }

    /// These rules with what `other` has as well in its order, in the places
    /// they hold between them.
    func inOrder(of other: MadeUpRules) -> MadeUpRules {
        func dealt<T>(_ mine: [T], _ theirs: [T], _ name: KeyPath<T, String>) -> [T] {
            let shared = theirs.compactMap { their in mine.first { $0[keyPath: name] == their[keyPath: name] } }
            var next = shared.makeIterator()
            return mine.map { item in
                theirs.contains { $0[keyPath: name] == item[keyPath: name] } ? next.next()! : item
            }
        }
        return MadeUpRules(tools: dealt(tools, other.tools, \.name).map { tool in
            let theirs = other.tools.first { $0.name == tool.name }?.rules ?? []
            return Tool(name: tool.name, rules: dealt(tool.rules, theirs, \.pattern))
        })
    }

    /// The list OpenCode makes of them, of which it follows the last match.
    private var list: [[String]] {
        tools.flatMap { tool in tool.rules.map { [tool.name, $0.pattern, $0.action] } }
    }

    /// Whether every rule `before` does not have still comes after the same
    /// ones as in `now`.
    func keepsNewRules(of now: MadeUpRules, since before: MadeUpRules) -> Bool {
        now.list.filter { !before.list.contains($0) }.allSatisfy { rule in
            Set(list.prefix { $0 != rule }) == Set(now.list.prefix { $0 != rule })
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
