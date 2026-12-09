import Foundation
import Testing
@testable import SwarmBar

@Suite("Remote row labelling")
struct RemoteRowTests {
    private func session(host: String?) -> AgentSession {
        AgentSession(
            id: UUID(), tool: .claudeCode, projectName: "AIF",
            status: .working(activity: "thinking"), host: host
        )
    }

    @Test("a local session shows no host badge")
    func localHasNoBadge() {
        #expect(RemoteRowLabel.badge(for: session(host: nil)) == nil)
    }

    @Test("a remote session shows its host as the badge")
    func remoteShowsHost() {
        #expect(RemoteRowLabel.badge(for: session(host: "devbox")) == "devbox")
    }

    @Test("an unreachable host says so in sentence case with no em dash")
    func unreachableNote() {
        let note = RemoteRowLabel.unreachableNote(
            host: "devbox", reachability: ["devbox": .unreachable("closed")])
        #expect(note == "Cannot reach devbox")
        #expect(!(note ?? "").contains("\u{2014}"))
    }

    @Test("a reachable host adds no note")
    func reachableHasNoNote() {
        #expect(RemoteRowLabel.unreachableNote(
            host: "devbox", reachability: ["devbox": .reachable]) == nil)
    }

    @Test("a local session never gets an unreachable note")
    func localNeverUnreachable() {
        #expect(RemoteRowLabel.unreachableNote(
            host: nil, reachability: ["devbox": .unreachable("closed")]) == nil)
    }

    // The compact row's badge is the only place a remote session's host
    // reaches VoiceOver (see CompactSessionRow.swift): its accessibility
    // label is `unreachableNote(...) ?? badge(...)`, composed from the two
    // functions above rather than a third one. These tests pin that exact
    // composition, in the same style as the five above.

    @Test("the badge announcement carries the host and the unreachable reason")
    func badgeAnnouncementCarriesUnreachableReason() {
        let s = session(host: "devbox")
        let announcement = RemoteRowLabel.unreachableNote(
            host: s.host, reachability: ["devbox": .unreachable("closed")]
        ) ?? RemoteRowLabel.badge(for: s)
        #expect(announcement == "Cannot reach devbox")
    }

    @Test("the badge announcement is just the host when reachable")
    func badgeAnnouncementIsHostWhenReachable() {
        let s = session(host: "devbox")
        let announcement = RemoteRowLabel.unreachableNote(
            host: s.host, reachability: ["devbox": .reachable]
        ) ?? RemoteRowLabel.badge(for: s)
        #expect(announcement == "devbox")
    }

    /// find_01L2yVWxi9SbaLkSZJz9Fqap: on a host watched as every user, any
    /// account can write state that reads like the user's own session. The
    /// row names the account whose home it was read from, so two rows with
    /// the same tool, project and path from two homes look different, and
    /// so does every banner and the reply composer.
    @Test("a remote row names the account whose home it was read from")
    func remoteRowNamesItsOwner() {
        var mine = session(host: "devbox")
        mine.remoteHome = "/home/u"
        mine.remoteOwner = "u"
        var theirs = session(host: "devbox")
        theirs.remoteHome = "/home/other"
        theirs.remoteOwner = "other"
        #expect(RemoteRowLabel.badge(for: mine) == "u@devbox")
        #expect(RemoteRowLabel.badge(for: theirs) == "other@devbox")
        #expect(RemoteRowLabel.badge(for: mine) != RemoteRowLabel.badge(for: theirs))

        #expect(RemoteRowLabel.subject(of: theirs) == "AIF on other@devbox")
        #expect(RemoteRowLabel.subject(of: session(host: "devbox")) == "AIF on devbox")
        #expect(RemoteRowLabel.subject(of: session(host: nil)) == "AIF")

        #expect(RemoteRowLabel.replyHeading(for: theirs) == "Reply to Claude Code on other@devbox")
        #expect(RemoteRowLabel.replyHeading(for: session(host: nil)) == "Reply to Claude Code")
    }
}
