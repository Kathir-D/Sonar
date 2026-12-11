import Foundation
import Testing
@testable import AutoPauseEngine

// `SpotifyAutomationEvidence` is process-wide state, so every test that
// touches it lives in this one serialized suite. Timestamps are injected, so
// "newer" never depends on two `Date()` calls landing in different ticks, and
// every -1743 that needs confirming gets a fake Apple Event, never a real one.

private let t0 = Date(timeIntervalSince1970: 9_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

/// errAEEventNotPermitted: the user turned the grant off.
private let refused: Int32 = -1743
/// errAEEventWouldRequireUserConsent: never asked, or reset with tccutil.
private let neverAsked: Int32 = -1744

/// Stand-ins for the one real read `recordProbe` sends to confirm a -1743.
private func spotifyRefuses(at time: Date) -> () -> Void {
    { SpotifyAutomationEvidence.recordFailure(code: Int(refused), at: time) }
}
private func spotifyAnswers(at time: Date) -> () -> Void {
    { SpotifyAutomationEvidence.recordSuccess(at: time) }
}
private func mustNotSend() { Issue.record("sent a real Apple Event") }

@Suite(.serialized)
struct AutomationEvidenceTests {
    init() { SpotifyAutomationEvidence.reset() }

    // MARK: - The bug: revoking the grant in System Settings

    @Test func aRevokedGrantBeatsTheCommandThatWorkedBeforeIt() {
        // Auto-Pause paused Spotify, then the user switched Automation off.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
        // The real event fails too, so the refusal is believed.
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60), confirm: spotifyRefuses(at: at(61)))
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func aRefusalTheRealEventContradictsIsNotBelieved() {
        // The check answers for a stale identity (say an ad-hoc rebuild) but
        // commands still reach Spotify. The command wins, so the row does not
        // flap to "blocked" after every successful pause.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60), confirm: spotifyAnswers(at: at(61)))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    @Test func aRefusalIsConfirmedOnlyOnce() {
        // Once the real event agrees, later probes record directly: a
        // revoke costs one extra Apple Event, not one per poll.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60), confirm: spotifyRefuses(at: at(61)))
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(62), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func aResetGrantBeatsTheCommandThatWorkedBeforeIt() {
        // `tccutil reset AppleEvents`: the OS will ask again, so the row must
        // offer "Grant…", not stay on "granted" or jump to System Settings.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        // Never confirmed with a real send: that would raise the prompt.
        SpotifyAutomationEvidence.recordProbe(status: neverAsked, at: at(60), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
    }

    // MARK: - What the fix must not break

    @Test(arguments: [
        Int32(0),       // noErr: the grant is there; nothing to correct
        Int32(-600),    // procNotFound: Spotify is not running
        Int32(-1712),   // errAETimeout: tccd did not answer in time
        Int32(-1742),   // sandbox block: not the user's switch
        Int32(-50),     // paramErr: a broken call, not an answer
    ])
    func aProbeThatSaysNothingAboutTheGrantKeepsRealSuccess(status: Int32) {
        // This is what keeps the hanging check from blocking Auto-Pause: only
        // a definite refusal may override a command that reached Spotify.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: status, at: at(60), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    @Test func grantingItAgainIsBelievedAtTheNextCommand() {
        // Revoke, then switch it back on: the next command that reaches
        // Spotify is the newest evidence and must win back "granted".
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60), confirm: spotifyRefuses(at: at(61)))
        SpotifyAutomationEvidence.recordSuccess(at: at(120))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    @Test func theLatestDefiniteAnswerSetsTheKindOfDenial() {
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(0), confirm: mustNotSend)
        SpotifyAutomationEvidence.recordProbe(status: neverAsked, at: at(10), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(20), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func noEvidenceIsUnknownAndAProbeAloneIsEnough() {
        #expect(SpotifyAutomationEvidence.verdict == .unknown)
        SpotifyAutomationEvidence.recordProbe(status: 0, at: at(0), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .unknown)
        // Nothing to contradict, so nothing to confirm.
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(0), confirm: mustNotSend)
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func neverAskedIsNotReportedAsRefused() {
        SpotifyAutomationEvidence.recordFailure(code: -1744, at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
        SpotifyAutomationEvidence.recordSuccess(at: at(10))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }
}
