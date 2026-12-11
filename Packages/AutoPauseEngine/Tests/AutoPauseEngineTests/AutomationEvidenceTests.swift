import Foundation
import Testing
@testable import AutoPauseEngine

// `SpotifyAutomationEvidence` is process-wide state, so every test that
// touches it lives in this one serialized suite. Timestamps are injected, so
// "newer" never depends on two `Date()` calls landing in different ticks.

private let t0 = Date(timeIntervalSince1970: 9_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

/// errAEEventNotPermitted: the user turned the grant off.
private let refused: Int32 = -1743
/// errAEEventWouldRequireUserConsent: never asked, or reset with tccutil.
private let neverAsked: Int32 = -1744

@Suite(.serialized)
struct AutomationEvidenceTests {
    init() { SpotifyAutomationEvidence.reset() }

    // MARK: - The bug: revoking the grant in System Settings

    @Test func aRevokedGrantBeatsTheCommandThatWorkedBeforeIt() {
        // Auto-Pause paused Spotify, then the user switched Automation off.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60))
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func aResetGrantBeatsTheCommandThatWorkedBeforeIt() {
        // `tccutil reset AppleEvents`: the OS will ask again, so the row must
        // offer "Grant…", not stay on "granted" or jump to System Settings.
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: neverAsked, at: at(60))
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
        SpotifyAutomationEvidence.recordProbe(status: status, at: at(60))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    @Test func grantingItAgainIsBelievedAtTheNextCommand() {
        // Revoke, then switch it back on: the next command that reaches
        // Spotify is the newest evidence and must win back "granted".
        SpotifyAutomationEvidence.recordSuccess(at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60))
        SpotifyAutomationEvidence.recordSuccess(at: at(120))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    @Test func aLateSuccessReportDoesNotUndoANewerRefusal() {
        // A command started before the revoke can finish after the probe
        // answered. Its timestamp is older, so it must not win.
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(60))
        SpotifyAutomationEvidence.recordSuccess(at: at(30))
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func theLatestDefiniteAnswerSetsTheKindOfDenial() {
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(0))
        SpotifyAutomationEvidence.recordProbe(status: neverAsked, at: at(10))
        #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(20))
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func noEvidenceIsUnknownAndAProbeAloneIsEnough() {
        #expect(SpotifyAutomationEvidence.verdict == .unknown)
        SpotifyAutomationEvidence.recordProbe(status: 0, at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .unknown)
        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }

    @Test func neverAskedIsNotReportedAsRefused() {
        SpotifyAutomationEvidence.recordFailure(code: -1744, at: at(0))
        #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
        SpotifyAutomationEvidence.recordSuccess(at: at(10))
        #expect(SpotifyAutomationEvidence.verdict == .granted)
    }

    // MARK: - Threads

    @Test func probeAndEngineWritingAtOnceEndOnTheNewestAnswer() async {
        // The probe runs on the permissions queue and commands run on the
        // engine's queue, so both write at once. Whatever the interleaving,
        // the newest timestamp decides.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<500 {
                group.addTask {
                    if i.isMultiple(of: 2) {
                        SpotifyAutomationEvidence.recordSuccess(at: at(Double(i)))
                    } else {
                        SpotifyAutomationEvidence.recordProbe(status: refused, at: at(Double(i)))
                    }
                }
            }
        }
        // 499 (a refusal) is the newest write.
        #expect(SpotifyAutomationEvidence.verdict == .denied)
    }
}
