import Foundation
import Testing
@testable import AutoPauseEngine

// Regression tests for the auto-pause reliability fixes (Resolve editing
// session that "did nothing"). Timestamps are injected; no sleeps except in the
// adapter test, which has to cross the adapter's real serial queue.

private let epoch = Date(timeIntervalSince1970: 5_000)
private func at(_ s: TimeInterval) -> Date { epoch.addingTimeInterval(s) }

// MARK: - Quiet is measured from the last sound actually heard

@Test func theResumeDelayCountsFromTheLastLoudSampleNotFromTheEndOfTheBridge() {
    var fusion = FusionState(activeDuration: 0.5, quietDuration: 1.0)
    let loud = AudioSignal(isActive: true, rms: 0.2, at: epoch, lastLoudAt: epoch)
    #expect(fusion.evaluate(poll: nil, tap: loud, now: at(0)) == .hold)
    #expect(fusion.evaluate(poll: nil, tap: loud, now: at(0.5)) == .candidate(source: "tap"))
    // The tap bridged a 0.375 s gap before reporting quiet; the last sound was
    // at +0.5. Quiet must be due at +1.5, not at +1.875.
    let quietAfterBridge = AudioSignal(isActive: false, rms: 0, at: at(0.875), lastLoudAt: at(0.5))
    #expect(fusion.evaluate(poll: nil, tap: quietAfterBridge, now: at(0.875)) == .hold)
    #expect(fusion.quietStreakStart == at(0.5))
    #expect(fusion.evaluate(poll: nil, tap: quietAfterBridge, now: at(1.5)) == .quiet)
}

@Test func aSignalWithoutALastLoudTimeKeepsTheOldQuietClock() {
    var fusion = FusionState(activeDuration: 0, quietDuration: 1.0)
    let quiet = AudioSignal(isActive: false, rms: nil)
    #expect(fusion.evaluate(poll: quiet, tap: nil, now: at(3)) == .hold)
    #expect(fusion.quietStreakStart == at(3))
}

// MARK: - Speech-like audio: short gaps must not reset the trigger

/// 120 ms syllables separated by gaps of up to 300 ms, the shape of ordinary
/// dialogue. With the old 0.15 s gap tolerance the loud streak restarted at
/// nearly every word and a 0.8 s trigger delay was never reached.
private func speechLikeRun(gapTolerance: TimeInterval, trigger: TimeInterval) -> Bool {
    var smoother = TapSmoother(config: TapConfig(threshold: 0.02, activeDuration: 0, gapTolerance: gapTolerance))
    var fusion = FusionState(activeDuration: trigger, quietDuration: 1.0)
    let pattern: [(loud: TimeInterval, gap: TimeInterval)] = [
        (0.12, 0.18), (0.12, 0.25), (0.12, 0.30), (0.12, 0.20), (0.12, 0.28), (0.12, 0.22),
        (0.12, 0.30), (0.12, 0.18), (0.12, 0.25),
    ]
    var t: TimeInterval = 0
    let block = 0.01
    for (loud, gap) in pattern {
        for (duration, rms) in [(loud, Float(0.08)), (gap, Float(0.001))] {
            var elapsed: TimeInterval = 0
            while elapsed < duration {
                let now = at(t)
                let active = smoother.sample(rms: rms, at: now)
                let signal = AudioSignal(isActive: active, rms: rms, at: now, lastLoudAt: smoother.lastLoudAt)
                if case .candidate = fusion.evaluate(poll: nil, tap: signal, now: now) { return true }
                t += block
                elapsed += block
            }
        }
    }
    return false
}

@Test func dialogueWithNormalWordGapsTriggersAPauseWithTheNewBridge() {
    #expect(speechLikeRun(gapTolerance: 0.35, trigger: 0.8))
}

// MARK: - A fade-in cut short by new sound keeps the user's volume

@Test func anInterruptedFadeInHandsTheUsersVolumeToTheNextDuck() throws {
    let fake = FakeSpotifyControl()
    fake.currentVolume = 80
    let adapter = SpotifyFadeAdapter(control: fake, mode: .fadeAndPause, fadeOutDuration: 0.2, fadeInDuration: 0.6)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.02
    adapter.duckSync(source: "tap")
    #expect(fake.state == .paused)
    #expect(fake.currentVolume == 0)

    // Sound comes back part-way up the fade-in: the duck lands on the
    // adapter's own queue, exactly as the engine sends it.
    var fired = false
    fake.volumeSetHook = { volume in
        guard !fired, volume >= 30 else { return }
        fired = true
        adapter.duck(source: "tap")
    }
    adapter.restore()
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, !(fired && adapter.isOwned && fake.state == .paused && fake.currentVolume == 0) {
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(fired)
    #expect(adapter.isOwned)
    #expect(fake.state == .paused)
    fake.volumeSetHook = nil

    // The next quiet must bring back 80, not the ~30 the fade had reached.
    adapter.restoreSync()
    #expect(fake.state == .playing)
    #expect(fake.currentVolume == 80)
    #expect(!adapter.isOwned)
}

// MARK: - Switching Auto-Pause back on starts from a clean slate

@Test func reEnablingClearsStreaksFromBeforeTheSwitchOff() throws {
    let controller = AutoPauseController(
        poll: StubPoll(), tap: nil,
        adapter: SpotifyFadeAdapter(control: FakeSpotifyControl(), mode: .instant))
    _ = controller.fusion.evaluate(poll: AudioSignal(isActive: true), tap: nil, now: Date().addingTimeInterval(-60))
    #expect(controller.fusion.loudStreakStart != nil)
    controller.enabled = false
    controller.enabled = true
    // The reset is hopped onto the engine queue; give it a moment.
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline, controller.fusion.loudStreakStart != nil { Thread.sleep(forTimeInterval: 0.01) }
    #expect(controller.fusion.loudStreakStart == nil)
}

private final class StubPoll: RefreshingDetector, @unchecked Sendable {
    let name = "poll"
    var latestSignal: AudioSignal? { AudioSignal(isActive: false) }
    var filter = SourceFilter()
    func start() {}
    func stop() {}
    func refresh() -> AudioSignal { AudioSignal(isActive: false) }
}

// MARK: - Spotify reports a pause late

/// Spotify obeys `pause` at once but keeps answering "playing" for a while
/// (~0.3 s measured on 1.3.12, longer under load).
private final class LaggySpotify: SpotifyControl, @unchecked Sendable {
    private let lock = NSLock()
    private var actual: SpotifyPlayerState = .playing
    private var pausedAt: Date?
    var lag: TimeInterval = 0.5
    var plays = 0
    var vol = 60
    func playerState() -> SpotifyPlayerState? {
        lock.lock(); defer { lock.unlock() }
        if actual == .paused, let at = pausedAt, Date().timeIntervalSince(at) < lag { return .playing }
        return actual
    }
    func volume() -> Int? { lock.lock(); defer { lock.unlock() }; return vol }
    func setVolume(_ value: Int) { lock.lock(); vol = value; lock.unlock() }
    func play() { lock.lock(); actual = .playing; pausedAt = nil; plays += 1; lock.unlock() }
    func pause() { lock.lock(); actual = .paused; pausedAt = Date(); lock.unlock() }
    func spotifyPID() -> pid_t? { 4321 }
}

@Test func aLatePauseReportIsNotMistakenForTheUserPressingPlay() {
    let spotify = LaggySpotify()
    let adapter = SpotifyFadeAdapter(control: spotify, mode: .instant)
    adapter.rereadDelay = 0
    let log = AdapterEventLog()
    adapter.onEvent = { log.record($0) }
    adapter.duckSync(source: "tap")
    adapter.reconcileSync()
    #expect(adapter.isOwned, "a stale 'playing' right after our pause relinquished the duck")
    #expect(!log.events.contains(.relinquished(.manuallyResumed)))
}

@Test func aQuickResumeAfterALatePauseReportStillPlaysTheMusic() {
    // Resume delay shorter than Spotify's reporting lag: the restore must
    // still recognise the pause as ours and press play, or the music stays
    // paused with nobody left to resume it.
    let spotify = LaggySpotify()
    let adapter = SpotifyFadeAdapter(control: spotify, mode: .instant)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "tap")
    adapter.restoreSync()
    #expect(spotify.plays == 1)
    #expect(spotify.playerState() == .playing)
    #expect(!adapter.isOwned)
}

// MARK: - Repeated restores coalesce (council round 1 blocker)

@Test func restoresSentEveryTickDoNotSupersedeEachOtherAndStrandTheVolume() {
    // The engine calls restore() on every quiet tick. With Spotify slow to
    // report our pause, the first restore is still reading state when the next
    // tick arrives. That must not count as "new sound": the fade-in has to
    // finish and hand back the user's volume.
    let spotify = LaggySpotify()
    spotify.lag = 0.3
    spotify.vol = 80
    let adapter = SpotifyFadeAdapter(control: spotify, mode: .fadeAndPause, fadeOutDuration: 0.2, fadeInDuration: 0.4)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.02
    adapter.duckSync(source: "tap")
    #expect(adapter.isOwned)
    #expect(spotify.volume() == 0)

    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        adapter.restore() // one per 0.1 s tick, as the engine sends them
        Thread.sleep(forTimeInterval: 0.1)
        if !adapter.isOwned, spotify.volume() == 80 { break }
    }
    #expect(!adapter.isOwned)
    #expect(spotify.playerState() == .playing)
    #expect(spotify.volume() == 80, "the restore was superseded by its own retries")
}

// MARK: - Council round 2

@Test func aSwitchFromPollToTapMidEpisodeDoesNotSkipTheResumeDelay() {
    // Poll was the loud one; the tap's last loud sample is minutes old. That
    // old timestamp must not count as the start of this quiet streak.
    var fusion = FusionState(activeDuration: 0.5, quietDuration: 1.0)
    let longAgo = at(-300)
    #expect(fusion.evaluate(poll: AudioSignal(isActive: true), tap: nil, now: at(0)) == .hold)
    #expect(fusion.evaluate(poll: AudioSignal(isActive: true), tap: nil, now: at(0.5)) == .candidate(source: "poll"))
    let tapQuiet = AudioSignal(isActive: false, rms: 0, at: at(0.625), lastLoudAt: longAgo)
    #expect(fusion.evaluate(poll: nil, tap: tapQuiet, now: at(0.625)) == .hold)
    #expect(fusion.quietStreakStart == at(0.625))
}

@Test func neverAskedIsNotReportedAsRefused() {
    SpotifyAutomationEvidence.reset()
    defer { SpotifyAutomationEvidence.reset() }
    SpotifyAutomationEvidence.recordFailure(code: -1744)
    #expect(SpotifyAutomationEvidence.verdict == .needsConsent)
    SpotifyAutomationEvidence.recordSuccess()
    #expect(SpotifyAutomationEvidence.verdict == .granted)
}

// MARK: - Council round 3

@Test func aDuckQueuedBehindAWaitingRestoreSupersedesIt() {
    // The restore waits in the queue behind a slow command; a duck lands in
    // the meantime. The restore must see itself superseded and not press play.
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .fadeAndPause, fadeOutDuration: 0, fadeInDuration: 0)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "tap")
    #expect(adapter.isOwned)
    fake.resetCalls()
    adapter.reconcile()          // occupies the queue first
    adapter.restore()            // queued, generation captured now
    adapter.duck(source: "tap")  // lands before the restore runs
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    #expect(!fake.calls.contains("play"), "a restore superseded while queued pressed play")
    #expect(adapter.isOwned)
    #expect(fake.state == .paused)
}

@Test func whenPollAndTapAreBothLoudTheTapsFreshTimestampStillCounts() {
    var fusion = FusionState(activeDuration: 0, quietDuration: 1.0)
    let both = AudioSignal(isActive: true, rms: 0.2, at: at(0), lastLoudAt: at(0))
    _ = fusion.evaluate(poll: AudioSignal(isActive: true), tap: both, now: at(0))
    let quiet = AudioSignal(isActive: false, rms: 0, at: at(0.375), lastLoudAt: at(0))
    #expect(fusion.evaluate(poll: AudioSignal(isActive: false), tap: quiet, now: at(0.375)) == .hold)
    #expect(fusion.quietStreakStart == at(0))
}

@Test func switchingAutoPauseOffWhileASupersededRestoreRunsIsNotSwallowed() {
    // A fade-in restore is running, a duck has superseded it, and the user
    // switches Auto-Pause off (one-shot restore, no more ticks). That restore
    // must still be dispatched, so Spotify does not stay paused.
    let fake = FakeSpotifyControl()
    fake.currentVolume = 60
    let adapter = SpotifyFadeAdapter(control: fake, mode: .fadeAndPause, fadeOutDuration: 0, fadeInDuration: 0.5)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.05
    adapter.duckSync(source: "tap")
    var fired = false
    fake.volumeSetHook = { volume in
        guard !fired, volume > 0 else { return }
        fired = true
        adapter.duck(source: "tap")   // new sound mid fade-in
        adapter.restore()             // Auto-Pause switched off
    }
    adapter.restore()
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, !(fired && !adapter.isOwned && fake.state == .playing && fake.currentVolume == 60) {
        Thread.sleep(forTimeInterval: 0.05)
    }
    fake.volumeSetHook = nil
    #expect(fired)
    #expect(fake.state == .playing, "the switch-off restore was swallowed")
    #expect(fake.currentVolume == 60)
    #expect(!adapter.isOwned)
}

// MARK: - Council round 3 (Big Pickle): every mode honours a superseding duck

private func supersededRestore(mode: DuckMode) -> FakeSpotifyControl {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: mode, fadeOutDuration: 0, fadeInDuration: 0)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "tap")
    fake.resetCalls()
    adapter.reconcile()          // occupies the queue
    adapter.restore()            // requested while quiet
    adapter.duck(source: "tap")  // sound is back before it runs
    Thread.sleep(forTimeInterval: 1.0)
    return fake
}

@Test func aSupersededInstantRestoreDoesNotPressPlay() {
    let fake = supersededRestore(mode: .instant)
    #expect(!fake.calls.contains("play"), "\(fake.calls)")
    #expect(fake.state == .paused)
}

@Test func aSupersededMuteOnlyRestoreDoesNotWriteTheVolumeBack() {
    let fake = supersededRestore(mode: .muteOnly)
    #expect(fake.volumesSet.allSatisfy { $0 == 0 }, "\(fake.volumesSet)")
    #expect(fake.currentVolume == 0)
}

// MARK: - Council round 4 (GPT-6 Luna)

@Test func aSupersededRestoreDoesNotClearTheFlagOfTheRestoreQueuedAfterIt() {
    // Spotify answers slowly (every state read takes 0.3 s) and the engine
    // sends restore() every 0.1 s. A restore superseded by a duck must not
    // clear the "queued" flag that now belongs to the next restore, or every
    // later tick supersedes the running restore and the music never returns.
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .instant)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "tap")
    fake.rereadHook = { Thread.sleep(forTimeInterval: 0.3) }
    adapter.restore()             // A
    adapter.duck(source: "tap")   // supersedes A
    let deadline = Date().addingTimeInterval(6)
    while Date() < deadline, adapter.isOwned {
        adapter.restore()         // quiet ticks
        Thread.sleep(forTimeInterval: 0.1)
    }
    fake.rereadHook = nil
    #expect(!adapter.isOwned, "the music never came back")
    #expect(fake.state == .playing)
}

// MARK: - A duck that lands behind a queued restore mid-fade-out

@Test func aDuckDuringAFadeOutSupersedesTheRestoreQueuedBeforeIt() {
    // A whole quiet period fits inside one fade-out: a quiet tick queues a
    // restore, then a loud tick calls duck() while the fade-out is still in
    // flight. That duck must supersede the queued restore. Otherwise the
    // restore runs as current, finds Spotify playing at a part-faded volume,
    // and gives up ownership; the next duck then takes that lowered volume as
    // the user's, and the music comes back too quiet.
    let fake = FakeSpotifyControl()
    fake.currentVolume = 80
    let adapter = SpotifyFadeAdapter(
        control: fake, mode: .fadeAndPause, fadeOutDuration: 0.5, fadeInDuration: 0)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.05
    let log = AdapterEventLog()
    adapter.onEvent = { log.record($0) }
    let injected = NSLock()
    var didInject = false
    fake.volumeSetHook = { [weak adapter] volume in
        injected.lock()
        defer { injected.unlock() }
        guard !didInject, volume <= 48 else { return }
        didInject = true
        adapter?.restore() // quiet tick
        adapter?.duck(source: "tap") // loud tick, fade-out still in flight
    }

    adapter.duck(source: "tap")
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline, !(adapter.isOwned && fake.state == .paused) {
        Thread.sleep(forTimeInterval: 0.02)
    }
    fake.volumeSetHook = nil
    #expect(adapter.isOwned)
    #expect(fake.state == .paused)
    #expect(!log.reasons.contains(.manuallyResumed),
            "the superseded restore relinquished a duck that was still fading out")

    // The volume only ever went down while the other app was loud.
    #expect(fake.volumesSet == fake.volumesSet.sorted(by: >), "\(fake.volumesSet)")

    adapter.restoreSync()
    #expect(!adapter.isOwned)
    #expect(fake.state == .playing)
    #expect(fake.currentVolume == 80, "the part-faded volume was kept as the user's")
}
