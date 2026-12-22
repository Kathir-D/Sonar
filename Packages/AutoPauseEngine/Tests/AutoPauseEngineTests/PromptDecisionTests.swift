import Foundation
import Testing
@testable import AutoPauseEngine

// The engine decides from the sound itself, not from the 0.1 s timer tick that
// happens to notice it. Fusion tests inject every time. Controller tests feed
// the tap by hand and never start the 0.1 s timer, so a decision in them can
// only come from the tap's wake-up or from the deadline tick.

private let epoch = Date(timeIntervalSince1970: 1_000)
private func at(_ seconds: TimeInterval) -> Date { epoch.addingTimeInterval(seconds) }

private func loud(since: TimeInterval, last: TimeInterval) -> AudioSignal {
    AudioSignal(isActive: true, rms: 0.2, at: at(last), lastLoudAt: at(last), loudSince: at(since))
}
private let silent = AudioSignal(isActive: false, rms: 0)

// MARK: - Fusion: the streak starts at the sound

@Test func theLoudStreakStartsAtTheSoundNotAtTheTickThatSeesIt() {
    var fusion = FusionState(activeDuration: 0.125, quietDuration: 0.25)
    _ = fusion.evaluate(poll: nil, tap: silent, now: at(0))
    #expect(fusion.evaluate(poll: nil, tap: loud(since: 0.0625, last: 0.125), now: at(0.125)) == .hold)
    #expect(fusion.loudStreakStart == at(0.0625))
    #expect(fusion.nextDeadline(after: at(0.125)) == at(0.1875))
    #expect(fusion.evaluate(poll: nil, tap: loud(since: 0.0625, last: 0.1875), now: at(0.1875))
        == .candidate(source: "tap"))
    #expect(fusion.nextDeadline(after: at(0.1875)) == nil)
}

@Test func aSoundThatWasAlreadyPlayingAtAResetGetsTheFullDelay() {
    // Switched off during a video, then on again. The onset is minutes old.
    var fusion = FusionState(activeDuration: 0.5, quietDuration: 1)
    _ = fusion.evaluate(poll: nil, tap: silent, now: at(0))
    _ = fusion.evaluate(poll: nil, tap: loud(since: 1, last: 2), now: at(2))
    fusion.reset()
    #expect(fusion.nextDeadline(after: at(2)) == nil)
    #expect(fusion.evaluate(poll: nil, tap: loud(since: 1, last: 300), now: at(300)) == .hold)
    #expect(fusion.loudStreakStart == at(300))
}

@Test func anOnsetFromBeforeTheTapTookOverFromPollIsNotCredited() {
    var fusion = FusionState(activeDuration: 0.5, quietDuration: 1)
    _ = fusion.evaluate(poll: silent, tap: nil, now: at(10))
    #expect(fusion.evaluate(poll: nil, tap: loud(since: 1, last: 10.125), now: at(10.125)) == .hold)
    #expect(fusion.loudStreakStart == at(10.125))
}

@Test func theQuietDeadlineCountsFromTheLastSoundHeard() {
    var fusion = FusionState(activeDuration: 0, quietDuration: 1)
    _ = fusion.evaluate(poll: nil, tap: loud(since: 0, last: 0), now: at(0))
    let quiet = AudioSignal(isActive: false, rms: 0, at: at(0.375), lastLoudAt: at(0))
    #expect(fusion.evaluate(poll: nil, tap: quiet, now: at(0.375)) == .hold)
    #expect(fusion.nextDeadline(after: at(0.375)) == at(1))
}

// MARK: - Fusion: clicks

/// Feeds 10 ms blocks through the real smoother with the app's settings and
/// evaluates on every block. Returns whether any evaluation asked for a pause.
private func pauses(loudBlocks: Int, activeDuration: TimeInterval) -> Bool {
    var smoother = TapSmoother(config: TapConfig(threshold: 0.01, activeDuration: 0, gapTolerance: 0.35))
    var fusion = FusionState(activeDuration: activeDuration, quietDuration: 0.3)
    _ = fusion.evaluate(poll: nil, tap: silent, now: at(0))
    for block in 1...150 {
        let now = at(Double(block) * 0.01)
        let active = smoother.sample(rms: block <= loudBlocks ? 0.2 : 0, at: now)
        let signal = AudioSignal(
            isActive: active, rms: 0, at: now,
            lastLoudAt: smoother.lastLoudAt, loudSince: smoother.loudStart)
        if case .candidate = fusion.evaluate(poll: nil, tap: signal, now: now) { return true }
    }
    return false
}

@Test func aClickDoesNotPauseButAShortSoundDoes() {
    // The gap bridge holds a click active for 0.35 s, longer than Instant's
    // 0.1 s delay, so the delay alone does not reject it.
    #expect(!pauses(loudBlocks: 1, activeDuration: 0.1))
    #expect(!pauses(loudBlocks: 2, activeDuration: 0.1)) // click across a block edge
    #expect(pauses(loudBlocks: 8, activeDuration: 0.1))
    #expect(pauses(loudBlocks: 1, activeDuration: 0), "a delay of 0 reacts to the first sample")
}

@Test func theClickRuleDoesNotChangeTheFadeDelay() {
    // Fade: 1 s delay. The 0.35 s bridge counts towards it, as it always did.
    #expect(!pauses(loudBlocks: 60, activeDuration: 1))
    #expect(pauses(loudBlocks: 70, activeDuration: 1))
}

// MARK: - Controller: who wakes the engine

private struct Rig {
    let controller: AutoPauseController
    let tap = TapDetector(config: TapConfig(threshold: 0.01, activeDuration: 0, gapTolerance: 0.35))
    let poll = RecordingPoll()
    let spotify = FakeSpotifyControl()
    let ducked = DispatchSemaphore(value: 0)
    let restored = DispatchSemaphore(value: 0)

    init(active: TimeInterval, quiet: TimeInterval) {
        let adapter = SpotifyFadeAdapter(control: spotify, mode: .instant)
        adapter.rereadDelay = 0
        controller = AutoPauseController(poll: poll, tap: tap, adapter: adapter)
        controller.fusion = FusionState(activeDuration: active, quietDuration: quiet)
        controller.adapterDispatch = .onAdapterQueue
        controller.onEvent = { [ducked, restored] event in
            if case .ducked = event { ducked.signal() }
            if event == .restored { restored.signal() }
        }
        controller.setPromptTicks(true)
        // One quiet block, one tick: the engine is watching a silent room.
        tap.feedForTesting(rms: 0.001, at: Date())
        controller.tickOnEngineQueue()
    }
}

@Test func blocksOfASteadySoundWakeTheEngineOnce() {
    let rig = Rig(active: 600, quiet: 600)
    // A tick with a live tap suspends poll once, so this counts ticks.
    let before = rig.poll.suspendCount
    let start = Date()
    for block in 0..<94 {
        rig.tap.feedForTesting(rms: 0.2, at: start.addingTimeInterval(Double(block) * 0.001))
    }
    rig.controller.waitUntilIdleForTesting()
    #expect(rig.poll.suspendCount == before + 1)
}

@Test func theDeadlineTickPausesOnceWithoutTheTimer() {
    let rig = Rig(active: 0.2, quiet: 600)
    // 60 ms of sound, so it is long enough to count.
    let onset = Date()
    rig.tap.feedForTesting(rms: 0.2, at: onset)
    rig.tap.feedForTesting(rms: 0.2, at: onset.addingTimeInterval(0.06))
    #expect(rig.ducked.wait(timeout: .now() + 10) == .success, "no tick at the deadline")
    #expect(Date().timeIntervalSince(onset) >= 0.2, "paused before the trigger delay was over")
    rig.controller.waitUntilIdleForTesting()
    #expect(rig.spotify.calls.filter { $0 == "pause" }.count == 1)
}

@Test func theQuietWakeUpResumesOnceWithoutTheTimer() {
    let rig = Rig(active: 0, quiet: 0.3)
    let onset = Date()
    rig.tap.feedForTesting(rms: 0.2, at: onset)
    #expect(rig.ducked.wait(timeout: .now() + 10) == .success)
    // The bridge (0.35 s) runs out, so the tap turns quiet. The rest of the
    // resume delay, if any, is up to the deadline tick.
    rig.tap.feedForTesting(rms: 0, at: onset.addingTimeInterval(0.4))
    #expect(rig.restored.wait(timeout: .now() + 10) == .success, "no tick when the tap went quiet")
    rig.controller.waitUntilIdleForTesting()
    #expect(rig.spotify.calls.filter { $0 == "play" }.count == 1)
}

@Test func noPromptTicksWhileSwitchedOffOrStopped() {
    let rig = Rig(active: 0, quiet: 0)
    rig.controller.enabled = false
    rig.tap.feedForTesting(rms: 0.2, at: Date())
    rig.controller.waitUntilIdleForTesting()
    #expect(!rig.spotify.calls.contains("pause"))

    let stopped = Rig(active: 0, quiet: 0)
    let before = stopped.poll.suspendCount
    stopped.controller.setPromptTicks(false)
    stopped.tap.feedForTesting(rms: 0.2, at: Date())
    stopped.controller.waitUntilIdleForTesting()
    #expect(stopped.poll.suspendCount == before)
}

@Test func aUsersTakeoverStillHoldsAgainstPromptTicks() {
    // The user pressed play while the other app was loud. A deadline tick or a
    // second sound in the same loud episode must not pause the music again.
    let rig = Rig(active: 0, quiet: 600)
    rig.tap.feedForTesting(rms: 0.2, at: Date())
    #expect(rig.ducked.wait(timeout: .now() + 10) == .success)
    rig.controller.waitUntilIdleForTesting()
    rig.controller.adapter.onEvent?(.relinquished(.manuallyResumed))
    rig.spotify.resetCalls()
    rig.tap.feedForTesting(rms: 0, at: Date().addingTimeInterval(1))
    rig.tap.feedForTesting(rms: 0.2, at: Date().addingTimeInterval(1.1))
    rig.controller.waitUntilIdleForTesting()
    #expect(rig.controller.isSuppressingDuckForTesting)
    #expect(!rig.spotify.calls.contains("pause"))
}

@Test func steadySoundStaysOneRunWithNoGapBridge() {
    // The quiet timer fires between two blocks of a sound that has not stopped.
    let tap = TapDetector(config: TapConfig(threshold: 0.01, activeDuration: 0, gapTolerance: 0))
    let start = Date()
    tap.feedForTesting(rms: 0.2, at: start)
    tap.checkForSilenceForTesting(at: start.addingTimeInterval(0.01))
    #expect(tap.latestSignal?.loudSince == start)
    // Blocks that stop arriving still end the run.
    tap.checkForSilenceForTesting(at: Date().addingTimeInterval(0.2))
    #expect(tap.latestSignal?.isActive == false)
}

@Test func aTapRebuildDuringASoundDoesNotResumeOverIt() {
    let rig = Rig(active: 0, quiet: 10)
    // The last block before the build is older than the resume delay.
    rig.tap.feedForTesting(rms: 0.2, at: Date().addingTimeInterval(-30))
    #expect(rig.ducked.wait(timeout: .now() + 10) == .success)
    // The first new buffers arrive before the build ends.
    rig.tap.setStateForTesting(capturing: true, rebuilding: true, loud: true)
    rig.controller.tickOnEngineQueue()
    #expect(rig.controller.drivingDetector == .poll)
    #expect(rig.controller.fusion.loudStreakStart == nil)
    // After the build: a tick on the old signal, then the quiet timer.
    rig.tap.setStateForTesting(capturing: true, loud: true)
    rig.controller.tickOnEngineQueue()
    rig.tap.checkForSilenceForTesting(at: Date().addingTimeInterval(0.5))
    rig.controller.waitUntilIdleForTesting()
    #expect(rig.tap.latestSignal?.isActive == false)
    #expect(!rig.spotify.calls.contains("play"))
}
