import Foundation
import Testing
@testable import SwarmBar

/// The check a press makes on the screen it is about to type into. The
/// script's handler and the helper's are held to the same cases.
@Suite("Prompt screen")
struct PromptScreenTests {
    private let prompt = ["  Run it?", "", "  $ make", "", "> 1. Yes", "  2. No", "", "  enter to confirm"]

    private func answer(notAbove: [String] = [], once: [String] = []) -> PromptAnswer {
        PromptAnswer(rows: prompt, notAbove: notAbove, once: once, keys: ["\n"])
    }

    private func screen(above: [String] = ["some output", ""], below: [String] = [""]) -> String {
        (above + prompt + below).joined(separator: "\n")
    }

    @Test func rowsAreTrimmedAndBlankOnesAtTheEndDropped() {
        #expect(PromptScreen.rows("a  \t\n\n b \n  \n\t\n") == ["a", "", " b"])
        #expect(PromptScreen.rows("a\r\nb\rc\n") == ["a", "b", "c"])
        #expect(PromptScreen.rows("\r\r\n") == [])
        #expect(PromptScreen.rows("") == [])
    }

    @Test func aRowEndingInAMarkedSpaceKeepsIt() {
        let row = "a \u{0301}"
        #expect(PromptScreen.rows(row).map { Array($0.unicodeScalars) } == [Array(row.unicodeScalars)])
    }

    @Test func thePromptMustBeTheLastThingOnScreen() {
        #expect(PromptScreen.stillShows(answer(), on: screen()))
        #expect(PromptScreen.stillShows(answer(), on: screen(above: [], below: ["   ", "", "\t"])))
        #expect(!PromptScreen.stillShows(answer(), on: screen(below: ["", "$ "])))
        #expect(!PromptScreen.stillShows(answer(), on: screen(below: ["> 1. Yes"])))
        #expect(!PromptScreen.stillShows(answer(), on: prompt.dropFirst().joined(separator: "\n")))
        #expect(!PromptScreen.stillShows(answer(), on: ""))
    }

    @Test func anyRowOfThePromptChangingRefuses() {
        for index in prompt.indices {
            var changed = prompt
            changed[index] += "x"
            #expect(!PromptScreen.stillShows(answer(), on: changed.joined(separator: "\n")), "row \(index)")
        }
        #expect(!PromptScreen.stillShows(
            answer(), on: screen().replacingOccurrences(of: "$ make", with: "$ MAKE")))
    }

    @Test func rowsAreComparedScalarForScalar() {
        let precomposed = PromptAnswer(rows: ["$ caf\u{E9}"], keys: ["y"])
        #expect(PromptScreen.stillShows(precomposed, on: "$ caf\u{E9}"))
        #expect(!PromptScreen.stillShows(precomposed, on: "$ cafe\u{301}"))
    }

    @Test func aForbiddenRowDirectlyAboveRefuses() {
        let boxed = answer(notAbove: ["|", "Subagent"])
        #expect(PromptScreen.stillShows(boxed, on: screen()))
        #expect(PromptScreen.stillShows(boxed, on: screen(above: ["  | far up", "plain"])))
        #expect(!PromptScreen.stillShows(boxed, on: screen(above: ["", "  | Subagent asks"])))
        #expect(PromptScreen.stillShows(boxed, on: screen(above: [])))
    }

    @Test func aSecondTitleAnywhereRefuses() {
        let titled = answer(once: ["Run it?", "Send it?"])
        #expect(PromptScreen.stillShows(titled, on: screen()))
        #expect(!PromptScreen.stillShows(titled, on: screen(above: ["Run it?", ""])))
        #expect(!PromptScreen.stillShows(titled, on: screen(above: ["    Send it? now", ""])))
        #expect(PromptScreen.stillShows(titled, on: screen(above: ["never Run it?", ""])))
        // A title the prompt itself does not carry proves nothing.
        #expect(!PromptScreen.stillShows(answer(once: ["Send it?"]), on: screen()))
    }

    @Test func anEmptyPromptIsNeverThere() {
        #expect(!PromptScreen.stillShows(PromptAnswer(rows: [], keys: ["y"]), on: screen()))
        #expect(!PromptScreen.stillShows(PromptAnswer(rows: [], keys: ["y"]), on: ""))
    }
}
