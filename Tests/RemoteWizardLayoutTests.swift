import AppKit
import Foundation
import SwiftUI
import Testing
@testable import SwarmBar

/// What step 3 costs to draw. A host decides how many changes its plan holds
/// and how long the path in each one is, and SwiftUI lays out every line of
/// a step at once, on the main thread. Synthetic hosts, users and paths only.
@Suite("Remote wizard layout")
@MainActor
struct RemoteWizardLayoutTests {
    /// That laying `long` out costs about what laying `usual` out does, which
    /// draws as many lines as any list may. Its lines are longer, which costs
    /// some six times as much on macOS 26. Drawing all of them would cost far
    /// more. Each is the quickest of two, so a slow or busy machine slows both
    /// sides alike, and one held up at just the wrong moments gets a few more
    /// tries at the long one, since a single quick layout shows that it can be.
    private func expectNoSlower(
        _ long: some View, than usual: some View, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        func layingOut(_ view: some View) -> Duration {
            let clock = ContinuousClock()
            return (0..<2).map { _ in
                clock.measure {
                    let hosting = NSHostingView(rootView: view.frame(width: 520, height: 560))
                    hosting.frame = CGRect(x: 0, y: 0, width: 520, height: 560)
                    hosting.layoutSubtreeIfNeeded()
                }
            }.min() ?? .zero
        }
        let most = layingOut(usual) * 12 + .milliseconds(300)
        var took = layingOut(long)
        for _ in 0..<5 where took > most { took = min(took, layingOut(long)) }
        #expect(took <= most, "\(took) against \(most)", sourceLocation: sourceLocation)
    }

    /// Step 3 for a host with `homes` homes that each list `profiles`
    /// profiles without settings, named with `scalar` at close to the
    /// longest a path may be.
    private func model(homes: Int, profiles: Int, scalar: String, length: Int = 960) async throws -> RemoteWizardModel {
        let paths = (0..<homes).map { "/home/u\($0)" }
        let root = try ProbeReplyTests.answered {
            $0["user"] = "root"
            $0["euid"] = 0
            $0["homes"] = paths.map { ["path": $0, "user": String($0.dropFirst(6))] }
            $0["tools"] = Dictionary(uniqueKeysWithValues: paths.map { ($0, ["claude"]) })
            $0["installed"] = [String: [String]]()
            $0["claude_dirs"] = Dictionary(uniqueKeysWithValues: paths.map { path in
                (path, (0..<profiles).map {
                    ["path": "\(path)/.claude-\($0)" + String(repeating: scalar, count: length), "settings": "missing"]
                })
            })
        }
        let services = FakeWizardServices()
        services.outcomes = ["devbox": [(RemoteWizardModelTests.probe("devbox", sudo: true), root, nil)]]
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        registry.upsert(RemoteHost(alias: "devbox", watchAs: .everyUser))
        let model = RemoteWizardModel(services: services, registry: registry)
        await model.startSetUp(alias: "devbox")
        return model
    }

    /// Letters make changes for SwarmBar to make, a control character ones
    /// for the person, whose path is escaped to six times its length.
    @Test(arguments: ["d", "\u{1}"], [RemoteWizardModel.SetupPath.swarmBar, .paste])
    func stepThreeDrawsAFewLinesHoweverManyChangesThereAre(scalar: String, path: RemoteWizardModel.SetupPath) async throws {
        let usual = try await model(homes: 1, profiles: WizardCopy.maxLines - 1, scalar: "d", length: 40)
        let hostile = try await model(homes: 3, profiles: 200, scalar: scalar)
        try #require(hostile.plan(for: "devbox")?.changes.count == 603)
        for model in [usual, hostile] { model.path["devbox"] = path }
        expectNoSlower(WizardSetupStep(model: hostile, index: 0, back: {}),
                       than: WizardSetupStep(model: usual, index: 0, back: {}))
    }

    /// The same changes while they are being made, when the list is drawn
    /// again after each one.
    @Test func theProgressListDrawsAFewLinesToo() async throws {
        let plan = try #require(try await model(homes: 16, profiles: 250, scalar: "d").plan(for: "devbox"))
        try #require(plan.changes.count == 4_016)
        let list = { (changes: [PlannedChange]) in
            WizardOutcomeList(changes: changes, progress: [:], isWorking: true, hostName: "devbox")
        }
        expectNoSlower(list(plan.changes), than: list(Array(plan.changes.prefix(WizardCopy.maxLines))))
    }

    /// A prompt has a few hundred bytes for every change, so it can be
    /// megabytes long whatever the files in it come to.
    @Test func aLongPromptIsDrawnOnlyInPart() {
        let line = "printf '%s  %s\\n' '\(SetupPlannerTests.sha(""))' '/home/u/.claude/settings.json' | sha256sum -c -\n"
        let block = { (count: Int) in
            WizardCodeBlock(text: String(repeating: line, count: count), copyLabel: "Copy prompt", maxHeight: 150)
        }
        expectNoSlower(block(15_000), than: block(WizardCodeBlock.maxDrawn / line.count))
        // A setup command is never cut: a part of one runs as nothing.
        #expect(WizardCodeBlock.maxDrawn > SetupCommand.maxBlobBytes + 1_024)
        let most = String(repeating: "x", count: WizardCodeBlock.maxDrawn)
        #expect(WizardCodeBlock.drawn(most) == most)
        #expect(WizardCodeBlock.drawn(most + "y") == most + "\n…\nThis is only the start of it. Copy takes all of it.")
    }

    /// What the lists say where they stop, and that a usual one is whole.
    @Test func longListsCountWhatTheyDoNotDraw() {
        let most = WizardCopy.maxLines
        let lines = (0..<900).map { "Add 4 hook entries to /home/u/.claude-\($0)/settings.json" }
        #expect(WizardCopy.listed(Array(lines.prefix(most))) == Array(lines.prefix(most)))
        #expect(WizardCopy.listed(lines) == Array(lines.prefix(most)) + ["and \(900 - most) more"])
        #expect(WizardCopy.listedEdits(lines) == WizardCopy.listed(lines))
        #expect(WizardCopy.notice("Lead:", ["a", "b"]) == "Lead:\n• a\n• b")
        #expect(WizardCopy.notice("Lead:", lines).components(separatedBy: "\n").count == most + 2)
        // A line is a line. What a person has to do is not cut short of it.
        let edit = String(repeating: "e", count: WizardCopy.maxEditScalars)
        #expect(WizardCopy.listed([edit]) == [DisplayText.line(edit)])
        #expect(WizardCopy.listedEdits([edit]) == [edit])
        #expect(WizardCopy.listedEdits([edit + "e"]) == [String(edit.dropLast()) + "…"])

        // A run of a usual length is drawn whole, whatever came of it.
        #expect(WizardCopy.outcomesDrawn([0: .done, 1: .byHand], of: most) == Array(0..<most))
        #expect(WizardCopy.outcomesNotDrawn([0: .done], of: most, drawn: most) == nil)
        // A long one moves along, and keeps what went wrong.
        var progress: [Int: SetupApplier.StepOutcome] = [:]
        #expect(WizardCopy.outcomesDrawn(progress, of: 900) == Array(0..<most))
        #expect(WizardCopy.outcomesNotDrawn(progress, of: 900, drawn: most) == "and \(900 - most) more")
        for index in 0..<100 { progress[index] = .done }
        progress[3] = .failed("disk full")
        progress[4] = .byHand
        progress[5] = .changed
        #expect(WizardCopy.outcomesDrawn(progress, of: 900) == [3, 5] + Array(100..<(98 + most)))
        #expect(WizardCopy.outcomesNotDrawn(progress, of: 900, drawn: most) == "and \(900 - most) more, 97 done")
        for index in 100..<900 { progress[index] = .done }
        #expect(WizardCopy.outcomesDrawn(progress, of: 900) == [3, 5])
        #expect(WizardCopy.outcomesNotDrawn(progress, of: 900, drawn: 2) == "and 898 more, 897 done")
        #expect(WizardCopy.outcomesNotDrawn([0: .done, 1: .done], of: 2, drawn: 0) == "2 done")
    }
}
