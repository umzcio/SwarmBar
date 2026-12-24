import Foundation
import Observation

/// Detects and toggles the per-tool integration pieces. Monitors work
/// with zero configuration; what installs here are the approval bridges:
/// Claude's hook entries, the Kimi-family [[hooks]] tables, and the
/// OpenCode plugin. Every touched config gets a one-time
/// .backup-swarmbar copy, and writes resolve symlinks first so shared
/// dotfiles (all Claude profiles symlink one settings.json) are edited
/// in place instead of being replaced by a regular file.
@MainActor
@Observable
final class IntegrationManager {
    enum InstallState: Equatable {
        case installed
        case notInstalled
        case toolMissing
        case noSetupNeeded
        case failed(String)

        var label: String {
            switch self {
            case .installed:     "Installed"
            case .notInstalled:  "Not installed"
            case .toolMissing:   "Not detected on this Mac"
            case .noSetupNeeded: "No setup needed"
            case .failed(let m): m
            }
        }
    }

    private(set) var states: [AgentTool: InstallState] = [:]

    /// What Settings says about the order of the permission rules in the
    /// OpenCode configs here, or nil when it is their owner's.
    private(set) var openCodeOrderNotice: String?
    /// Whether "Restore order" can put any of them back.
    private(set) var canRestoreOpenCodeOrder = false

    /// Marks a bridge script that posts to SwarmBar's owner-only Unix
    /// socket. An installed copy in Application Support without this
    /// marker predates the socket and posts to the loopback port, which
    /// any process can hold while SwarmBar is not running, so it counts as
    /// not installed until it is refreshed or the toggle overwrites it.
    static let bridgeMarker = "swarmbar-bridge-v3"

    private let fm = FileManager.default
    /// Whose tools these are. This user's home, except in tests.
    private let home: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    private var appSupport: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwarmBar")
    }

    // MARK: - Detection

    func refresh() {
        states[.claudeCode] = detectClaude()
        states[.codex] = fm.fileExists(atPath: home.appendingPathComponent(".codex").path)
            ? .noSetupNeeded : .toolMissing
        states[.grokBuild] = fm.fileExists(atPath: home.appendingPathComponent(".grok").path)
            ? .noSetupNeeded : .toolMissing
        // Nothing to install: the conversation database gives status, and
        // approve/deny are terminal keystrokes. See AntigravityMonitor.
        states[.antigravity] = fm.fileExists(
            atPath: home.appendingPathComponent(".gemini/antigravity-cli").path)
            ? .noSetupNeeded : .toolMissing
        states[.kimiCode] = detectTomlTool(configDir: ".kimi-code")
        states[.bearCode] = detectTomlTool(configDir: ".bearcode")
        states[.openCode] = detectOpenCode()
        refreshOpenCodeOrder()
    }

    private func refreshOpenCodeOrder() {
        let orders = openCodeConfigs.map { config in
            (path: (config.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath,
             order: ruleOrder(config))
        }
        let notices = orders.compactMap { $0.order.notice($0.path) }
        openCodeOrderNotice = notices.isEmpty ? nil : notices.joined(separator: "\n")
        canRestoreOpenCodeOrder = orders.contains { if case .sorted(restored: _?) = $0.order { true } else { false } }
    }

    private func detectClaude() -> InstallState {
        let settings = home.appendingPathComponent(".claude/settings.json")
        guard fm.fileExists(atPath: home.appendingPathComponent(".claude").path) else {
            return .toolMissing
        }
        let text = (try? String(contentsOf: settings, encoding: .utf8)) ?? ""
        guard ClaudeHookTransform.isInstalled(text) else { return .notInstalled }
        return scriptIsCurrent(named: "swarmbar-hook.sh") ? .installed : .notInstalled
    }

    private func detectTomlTool(configDir: String) -> InstallState {
        let dir = home.appendingPathComponent(configDir)
        guard fm.fileExists(atPath: dir.path) else { return .toolMissing }
        let text = (try? String(contentsOf: dir.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
        guard TomlHooksTransform.isInstalled(text) else { return .notInstalled }
        return scriptIsCurrent(named: "swarmbar-kimi-hook.sh") ? .installed : .notInstalled
    }

    /// True unless the toggle previously copied an older script into
    /// Application Support that predates the token. A config referencing a
    /// hand-installed script that lives elsewhere (pointing straight at the
    /// repo's scripts/, already updated in place) has no copy here at all,
    /// so it is left alone.
    private func scriptIsCurrent(named name: String) -> Bool {
        let installed = appSupport.appendingPathComponent(name)
        guard fm.fileExists(atPath: installed.path) else { return true }
        let text = (try? String(contentsOf: installed, encoding: .utf8)) ?? ""
        return text.contains(Self.bridgeMarker)
    }

    private func detectOpenCode() -> InstallState {
        let configDir = home.appendingPathComponent(".config/opencode")
        let dataDir = home.appendingPathComponent(".local/share/opencode")
        guard fm.fileExists(atPath: configDir.path) || fm.fileExists(atPath: dataDir.path) else {
            return .toolMissing
        }
        guard let config = openCodeConfigURL() else { return .notInstalled }
        let text = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        return OpenCodeConfigTransform.isInstalled(text) ? .installed : .notInstalled
    }

    // MARK: - Toggling

    func setEnabled(_ tool: AgentTool, _ enabled: Bool) {
        do {
            switch tool {
            case .claudeCode:
                try toggleClaude(enabled)
            case .kimiCode:
                try toggleToml(configDir: ".kimi-code", enabled: enabled)
            case .bearCode:
                try toggleToml(configDir: ".bearcode", enabled: enabled)
            case .openCode:
                try toggleOpenCode(enabled)
            case .codex, .grokBuild, .antigravity:
                break
            }
            refresh()
        } catch {
            states[tool] = .failed(error.localizedDescription)
        }
    }

    private func toggleClaude(_ enabled: Bool) throws {
        let settings = home.appendingPathComponent(".claude/settings.json")
        let text = try readOrEmpty(settings, fallback: "{}\n")
        let updated: String
        if enabled {
            let script = try installScript(named: "swarmbar-hook.sh")
            updated = try ClaudeHookTransform.install(text, scriptPath: script.path)
        } else {
            updated = try ClaudeHookTransform.uninstall(text)
        }
        try writeBackedUp(updated, to: settings)
    }

    private func toggleToml(configDir: String, enabled: Bool) throws {
        let config = home.appendingPathComponent(configDir).appendingPathComponent("config.toml")
        let text = try readOrEmpty(config, fallback: "")
        let updated: String
        if enabled {
            let script = try installScript(named: "swarmbar-kimi-hook.sh")
            updated = TomlHooksTransform.install(text, scriptPath: script.path)
        } else {
            updated = TomlHooksTransform.uninstall(text)
        }
        try writeBackedUp(updated, to: config)
    }

    private func toggleOpenCode(_ enabled: Bool) throws {
        let pluginDir = home.appendingPathComponent(".config/opencode/plugins")
        let plugin = pluginDir.appendingPathComponent("swarmbar.js")
        let config = openCodeConfigURL()
            ?? home.appendingPathComponent(".config/opencode/opencode.json")
        let text = try readOrEmpty(config, fallback: "{}\n")
        // The config is worked out before anything is written, so one that
        // is refused leaves no plugin file behind that nothing names.
        if enabled {
            let updated = try OpenCodeConfigTransform.install(
                text, pluginSpec: "file://\(plugin.path)")
            try fm.createDirectory(at: pluginDir, withIntermediateDirectories: true)
            let bundled = try bundledResource(named: "swarmbar-opencode.js")
            try bundled.write(to: plugin, atomically: true, encoding: .utf8)
            if updated != text { try writeBackedUp(updated, to: config) }
        } else {
            let updated = try OpenCodeConfigTransform.uninstall(text)
            if updated != text { try writeBackedUp(updated, to: config) }
            try? fm.removeItem(at: plugin)
        }
    }

    private func openCodeConfigURL() -> URL? { openCodeConfigs.first }

    /// The configs that are there, the one the switch edits first.
    private var openCodeConfigs: [URL] {
        ["opencode.jsonc", "opencode.json"]
            .map { home.appendingPathComponent(".config/opencode").appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// Puts the permission rules back in the order the backup has them,
    /// and changes nothing else.
    func restoreOpenCodeOrder() {
        do {
            for config in openCodeConfigs {
                if case .sorted(let restored?) = ruleOrder(config) { try writeBackedUp(restored, to: config) }
            }
            refresh()
        } catch {
            states[.openCode] = .failed(error.localizedDescription)
        }
    }

    /// With no backup there was no order before SwarmBar: it never changed
    /// the file, or it made it.
    private func ruleOrder(_ config: URL) -> OpenCodeRuleOrder {
        let backup = backupURL(for: config)
        guard fm.fileExists(atPath: backup.path) else { return .owners }
        return .of(try? readOrEmpty(config, fallback: ""), backup: try? readOrEmpty(backup, fallback: ""))
    }

    // MARK: - File plumbing

    /// Copies a bundled script into Application Support and returns its
    /// installed location, so configs never point into the app bundle
    /// (which moves on every update).
    /// The bridge scripts a toggle copies into Application Support.
    nonisolated static let bridgeScripts = ["swarmbar-hook.sh", "swarmbar-kimi-hook.sh"]

    /// The bundled script when an installed copy exists and differs from
    /// it, otherwise nil. A missing copy stays missing: it means the bridge
    /// was never switched on, and creating one would opt the user in.
    nonisolated static func refreshedScript(installed: String?, bundled: String) -> String? {
        guard let installed, installed != bundled else { return nil }
        return bundled
    }

    /// Brings already-installed bridge scripts up to the bundled version at
    /// launch. Only SwarmBar's own script files are touched, never an
    /// agent's config: the toggle is the only thing that writes those, and
    /// re-toggling would rewrite Kimi's config.toml, where one unrecognized
    /// event name drops the whole hooks section. Without this, a fixed
    /// script only reached users who happened to flip the toggle again.
    nonisolated static func refreshInstalledScripts() {
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwarmBar")
        // The OpenCode plugin is SwarmBar's own file too, installed beside
        // OpenCode's config rather than here. Only an existing copy is
        // refreshed; its config entry is never touched.
        let plugin = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/opencode/plugins/swarmbar.js")
        let targets = bridgeScripts.map { ($0, dir.appendingPathComponent($0)) }
            + [("swarmbar-opencode.js", plugin)]
        for (name, destination) in targets {
            guard let source = Bundle.main.url(forResource: name, withExtension: nil),
                  let bundled = try? String(contentsOf: source, encoding: .utf8)
            else { continue }
            switch refreshScript(at: destination, bundled: bundled) {
            case .leftLinked:
                SwarmLog.log("SwarmBar: \(destination.path) is a symbolic link, so it was not refreshed. "
                    + "Update what it points to, or switch the bridge off and on in Settings.")
            case .failed(let error):
                SwarmLog.log("SwarmBar: could not refresh \(name): \(error)")
            case .absent, .current, .refreshed:
                break
            }
        }
    }

    enum ScriptRefresh: Equatable {
        case absent, current, refreshed, leftLinked
        case failed(String)
    }

    /// Replaces one installed script with the bundled text, if it exists
    /// and differs. A symbolic link is left alone: the atomic write would
    /// replace the link with a plain copy, and a linked plugin is someone
    /// keeping that file elsewhere on purpose (a checkout of this repo, a
    /// dotfiles folder), which SwarmBar has no business writing into. The
    /// file keeps the mode it had, so a plugin installed 0644 stays 0644.
    nonisolated static func refreshScript(at destination: URL, bundled: String) -> ScriptRefresh {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: destination.path) else { return .absent }
        if attributes[.type] as? FileAttributeType == .typeSymbolicLink { return .leftLinked }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return .absent }
        guard let updated = refreshedScript(
            installed: try? String(contentsOf: destination, encoding: .utf8), bundled: bundled)
        else { return .current }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.int16Value ?? 0o644
        do {
            try updated.write(to: destination, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: destination.path)
            return .refreshed
        } catch {
            return .failed("\(error)")
        }
    }

    private func installScript(named name: String) throws -> URL {
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let destination = appSupport.appendingPathComponent(name)
        let contents = try bundledResource(named: name)
        try contents.write(to: destination, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        return destination
    }

    private func bundledResource(named name: String) throws -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else {
            throw IntegrationTransformError.unparseable("\(name) missing from the app bundle")
        }
        return text
    }

    /// The file's text, byte for byte: `String(contentsOf:)` would drop a
    /// byte order mark, and so take it out of a file written back.
    private func readOrEmpty(_ url: URL, fallback: String) throws -> String {
        guard fm.fileExists(atPath: url.resolvingSymlinksInPath().path) else { return fallback }
        guard let text = String(validating: try Data(contentsOf: url), as: UTF8.self) else {
            throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: url.path])
        }
        return text
    }

    /// One-time backup beside the original, then write through any
    /// symlink so shared dotfiles stay shared.
    private func writeBackedUp(_ text: String, to url: URL) throws {
        let resolved = url.resolvingSymlinksInPath()
        let backup = backupURL(for: url)
        if fm.fileExists(atPath: resolved.path), !fm.fileExists(atPath: backup.path) {
            try fm.copyItem(at: resolved, to: backup)
        }
        try Self.writePreservingLinks(text, to: resolved)
    }

    /// Beside the file itself, wherever a link to it is.
    private func backupURL(for url: URL) -> URL {
        url.resolvingSymlinksInPath().appendingPathExtension("backup-swarmbar")
    }

    /// Writes `text` to `url` so that every hardlink to it sees the new
    /// content.
    ///
    /// An atomic write stages a temp file and renames it over the
    /// destination, which swaps in a fresh inode: any other hardlink keeps
    /// pointing at the old one and silently goes stale. Config files shared
    /// between agent profiles by hardlink would then be updated in one place
    /// only, so a toggle would look applied while most profiles kept the old
    /// hooks.
    ///
    /// Symlinks are not affected either way (the caller has already resolved
    /// them), so the common single-link case keeps the atomic write and its
    /// crash safety. Only a genuinely hardlinked file takes the in place
    /// path, where preserving the inode is worth losing atomicity.
    nonisolated static func writePreservingLinks(_ text: String, to url: URL) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let links = (attributes?[.referenceCount] as? Int) ?? 1
        guard links > 1 else {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
    }
}
