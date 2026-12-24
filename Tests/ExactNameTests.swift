import Foundation
import Testing
@testable import SwarmBar

/// A host's names are told apart as the host does it, and looking at one
/// takes no longer than its length says.
struct ExactNameTests {
    @Test func anAccentPutTogetherInAnotherWayIsAnotherName() {
        let composed = "jos\u{E9}", decomposed = "jose\u{301}"
        #expect(composed == decomposed)
        #expect(ExactName(composed) != ExactName(decomposed))
        #expect(ExactName(composed) == ExactName(String(decoding: Array(composed.utf8), as: UTF8.self)))
        #expect(Set([composed, decomposed, composed].map(ExactName.init)).count == 2)
        var table = [ExactName(composed): 1]
        #expect(table[ExactName(decomposed)] == nil)
        table[ExactName(decomposed)] = 2
        #expect(table[ExactName(composed)] == 1 && table.count == 2)
    }

    /// The order names are listed in is the one they always had.
    @Test func namesComeInTheOrderStringsDo() {
        let names = ["", "a", "a ", "aa", "ab", "b", "B", "_www", "root", "z\u{E9}ro", "zero", "\u{E9}", "\u{416}", "\u{4E2D}", "\u{1F600}", "a\u{0}"]
        #expect(names.map(ExactName.init).sorted().map(\.text) == names.sorted())
        for one in names {
            for other in names {
                #expect((ExactName(one) < ExactName(other)) == (one < other), "\(one.debugDescription) \(other.debugDescription)")
                #expect((ExactName(one) == ExactName(other)) == (one == other))
            }
        }
    }
}
