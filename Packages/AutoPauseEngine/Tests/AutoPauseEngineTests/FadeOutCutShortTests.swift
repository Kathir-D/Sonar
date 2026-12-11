import Foundation
import Testing
@testable import AutoPauseEngine

/// A quiet tick and a loud tick that both land inside one fade-out.
///
/// The restore queued by the quiet tick bumps the generation, so the fade-out
/// stops before it reaches the pause. The duck from the loud tick must
/// supersede that restore and finish the fade-out. These tests drive every
/// order of ticks we know of through that gap, using the fake's
/// `volumeSetHook` to fire at an exact point of the fade.

private let userVolume = 80

/// Runs `body` once, the first time the fade-out reaches `threshold`.
private final class Trigger: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    let threshold: Int
    init(threshold: Int) { self.threshold = threshold }

    func fireOnce(at volume: Int, _ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !fired, volume <= threshold else { return }
        fired = true
        body()
    }
}

private struct Rig {
    let fake: FakeSpotifyControl
    let adapter: SpotifyFadeAdapter
    let log: AdapterEventLog
}

/// Starts an async duck and runs `inject` on the adapter's queue, mid-fade,
/// when the volume first drops to `threshold`.
private func cutShortRig(
    mode: DuckMode = .fadeAndPause,
    threshold: Int = 48,
    fadeIn: TimeInterval = 0,
    inject: @escaping (SpotifyFadeAdapter, FakeSpotifyControl) -> Void
) -> Rig {
    let fake = FakeSpotifyControl()
    fake.currentVolume = userVolume
    let adapter = SpotifyFadeAdapter(
        control: fake, mode: mode, fadeOutDuration: 0.4, fadeInDuration: fadeIn)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.02
    let log = AdapterEventLog()
    adapter.onEvent = { log.record($0) }
    let trigger = Trigger(threshold: mode == .muteOnly ? 0 : threshold)
    fake.volumeSetHook = { [weak adapter, unowned fake] volume in
        guard let adapter else { return }
        trigger.fireOnce(at: volume) { inject(adapter, fake) }
    }
    adapter.duck(source: "tap")
    return Rig(fake: fake, adapter: adapter, log: log)
}

/// Polls `condition` for up to `timeout` seconds.
@discardableResult
private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// Waits for the queue to go quiet: the same answer twice, 0.15 s apart.
private func settle(_ rig: Rig) {
    var last = ""
    for _ in 0..<200 {
        let now = "\(rig.adapter.isOwned)|\(rig.fake.state)|\(rig.fake.calls.count)"
        if now == last { return }
        last = now
        Thread.sleep(forTimeInterval: 0.15)
    }
}

private func pauses(_ fake: FakeSpotifyControl) -> Int {
    fake.calls.filter { $0 == "pause" }.count
}

// MARK: - The gap between the cut-short fade and the duck that finishes it

@Test func aReconcileInTheGapDoesNotReadTheCutShortFadeAsTheUserPressingPlay() {
    // The engine reconciles every tick. One that lands after the fade stopped
    // and before the duck finishes it sees Spotify playing with no duck in
    // progress. That is still our own fade, not the user.
    let rig = cutShortRig { adapter, _ in
        adapter.restore()
        adapter.reconcile()
        adapter.duck(source: "tap")
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.fake.state == .paused)
    #expect(rig.log.reasons.isEmpty, "\(rig.log.reasons)")
    rig.adapter.restoreSync()
    #expect(rig.fake.currentVolume == userVolume)
}

@Test func manyLoudTicksAfterTheRestoreFinishTheFadeOnce() {
    // At 10 Hz several loud ticks can land before the queue catches up. Only
    // the first supersedes the restore; the rest must not stop the fade the
    // first one resumed, and nothing may pause twice.
    let rig = cutShortRig { adapter, _ in
        adapter.restore()
        for _ in 0..<5 { adapter.duck(source: "tap") }
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.fake.state == .paused)
    #expect(pauses(rig.fake) == 1, "\(rig.fake.calls)")
    #expect(rig.log.ducks.count == 1)
    #expect(rig.fake.volumesSet == rig.fake.volumesSet.sorted(by: >))
}

@Test func loudTicksThatKeepComingWhileTheResumedFadeRunsDoNotStopIt() {
    // The resumed fade marks a duck in progress again, so the engine's next
    // loud ticks must leave its generation alone.
    let rig = cutShortRig { adapter, _ in
        adapter.restore()
        adapter.duck(source: "tap")
    }
    let deadline = Date().addingTimeInterval(1.5)
    while Date() < deadline, !(rig.adapter.isOwned && rig.fake.state == .paused) {
        rig.adapter.duck(source: "tap")
        Thread.sleep(forTimeInterval: 0.02)
    }
    settle(rig)
    #expect(rig.fake.state == .paused)
    #expect(rig.fake.currentVolume == 0)
    #expect(pauses(rig.fake) == 1)
    rig.adapter.restoreSync()
    #expect(rig.fake.currentVolume == userVolume)
}

// MARK: - The restore that nothing supersedes

@Test func aQuietPeriodInsideTheFadeOutWithNoLaterSoundFadesTheVolumeBack() {
    // The other app went quiet mid-fade and stayed quiet. The restore owns the
    // outcome: Spotify never paused, so it fades back to the user's volume.
    let rig = cutShortRig(fadeIn: 0.2) { adapter, _ in adapter.restore() }
    waitUntil { !rig.adapter.isOwned }
    settle(rig)
    #expect(!rig.adapter.isOwned)
    #expect(rig.fake.state == .playing)
    #expect(rig.fake.currentVolume == userVolume)
    #expect(pauses(rig.fake) == 0)
    let lowest = rig.fake.volumesSet.firstIndex { $0 <= 48 }!
    let back = Array(rig.fake.volumesSet[(lowest + 1)...])
    #expect(back.count > 2, "jumped back instead of fading: \(rig.fake.volumesSet)")
    #expect(back == back.sorted(), "\(back)")
    // A completed cycle, not a manual resume: the engine holds off the next
    // duck after a manual resume, so Spotify would play over the next sound.
    #expect(rig.log.reasons.isEmpty, "\(rig.log.reasons)")
    #expect(rig.log.events.last == .restored)
}

@Test func aLoudTickWhileTheRestoreReadsTheStateStillWins() {
    // The other order: the cut-short duck has returned and the restore is
    // already running when the loud tick lands, during its state read.
    let rig = cutShortRig { adapter, fake in
        fake.rereadHook = { [unowned fake, weak adapter] in
            fake.rereadHook = nil
            adapter?.duck(source: "tap")
        }
        adapter.restore()
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.fake.state == .paused)
    #expect(rig.fake.currentVolume == 0)
    #expect(rig.log.reasons.isEmpty, "\(rig.log.reasons)")
    #expect(!rig.log.events.contains(.restored))
    rig.adapter.restoreSync()
    #expect(rig.fake.currentVolume == userVolume)
}

@Test func theCutShortMarkDoesNotOutliveTheRestoreThatReleasedIt() {
    // After the restore above has released ownership, the next sound is a new
    // duck: it must probe and own Spotify afresh from the user's volume, not
    // take the "finish a cut-short fade" path.
    let rig = cutShortRig { adapter, _ in adapter.restore() }
    waitUntil { !rig.adapter.isOwned }
    settle(rig)
    rig.fake.volumeSetHook = nil
    rig.adapter.duckSync(source: "tap")
    #expect(rig.log.ducks.count == 2, "the second sound was not a fresh duck")
    #expect(rig.fake.state == .paused)
    rig.adapter.restoreSync()
    #expect(rig.fake.state == .playing)
    #expect(rig.fake.currentVolume == userVolume)
}

@Test func quietLoudQuietInsideOneFadeOutEndsPlayingAtTheUsersVolume() {
    let rig = cutShortRig(fadeIn: 0.1) { adapter, _ in
        adapter.restore()
        adapter.duck(source: "tap")
        adapter.restore()
    }
    waitUntil { !rig.adapter.isOwned && rig.fake.state == .playing && rig.fake.currentVolume == userVolume }
    settle(rig)
    #expect(!rig.adapter.isOwned)
    #expect(rig.fake.state == .playing)
    #expect(rig.fake.currentVolume == userVolume)
    #expect(rig.fake.volumesSet.allSatisfy { $0 <= userVolume })
}

// MARK: - Same pid or hands off

@Test func aSpotifyRestartedBeforeTheResumedFadeIsNotPaused() {
    // The new instance is not ours. Changing the pid during the stale
    // restore's state read lands it after the restore's own pid check, so the
    // only thing left to notice is the duck that would finish the fade.
    let rig = cutShortRig { adapter, fake in
        fake.rereadHook = { [unowned fake] in
            fake.rereadHook = nil
            fake.pid = 9999
        }
        adapter.restore()
        adapter.duck(source: "tap")
    }
    waitUntil { rig.log.reasons.contains(.pidChanged) }
    settle(rig)
    #expect(rig.log.reasons.first == .pidChanged, "\(rig.log.reasons)")
    #expect(pauses(rig.fake) == 0, "\(rig.fake.calls)")
}

@Test func aMomentaryPidMissKeepsTheDuckForTheNextTick() {
    // A pid lookup can miss for a moment. The normal duck path just tries
    // again next tick; letting go here would leave Spotify playing part-faded
    // with nobody to finish the fade or give the volume back.
    let rig = cutShortRig { adapter, fake in
        fake.rereadHook = { [unowned fake] in
            fake.rereadHook = nil
            fake.pid = nil
        }
        adapter.restore()
        adapter.duck(source: "tap")
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.log.reasons.isEmpty, "\(rig.log.reasons)")
    #expect(pauses(rig.fake) == 0)

    rig.fake.pid = 1234
    rig.adapter.duckSync(source: "tap")
    #expect(rig.fake.state == .paused)
    #expect(rig.fake.currentVolume == 0)
    rig.adapter.restoreSync()
    #expect(rig.fake.currentVolume == userVolume)
}

@Test func aSpotifyThatReallyQuitIsLetGoByTheNextReconcile() {
    let rig = cutShortRig { adapter, fake in
        fake.rereadHook = { [unowned fake] in
            fake.rereadHook = nil
            fake.pid = nil
        }
        adapter.restore()
        adapter.duck(source: "tap")
    }
    settle(rig)
    rig.adapter.reconcileSync()
    #expect(!rig.adapter.isOwned)
    #expect(rig.log.reasons == [.playerGone], "\(rig.log.reasons)")
    #expect(pauses(rig.fake) == 0)
}

// MARK: - Other modes

@Test func muteOnlyAlsoLetsALoudTickSupersedeTheRestoreQueuedMidDuck() {
    // Mute-only marks a duck in progress around its single volume write, so
    // the same race could hand the volume back while the other app was loud.
    let rig = cutShortRig(mode: .muteOnly) { adapter, _ in
        adapter.restore()
        adapter.duck(source: "tap")
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.fake.currentVolume == 0)
    #expect(rig.fake.volumesSet.allSatisfy { $0 == 0 }, "the volume came back while the other app was loud")
    #expect(!rig.log.events.contains(.restored))
    rig.adapter.restoreSync()
    #expect(rig.fake.currentVolume == userVolume)
    #expect(!rig.adapter.isOwned)
}

@Test func muteOnlyRecordsTheDuckedVolumeSoAUserChangeIsStillSeen() {
    // The cut-short mute skipped recording the ducked volume. Without it the
    // adapter cannot tell the user moving the slider from its own mute, and
    // the restore would write the old volume over the user's choice.
    let rig = cutShortRig(mode: .muteOnly) { adapter, _ in
        adapter.restore()
        adapter.duck(source: "tap")
    }
    settle(rig)
    rig.fake.currentVolume = 30 // the user, mid-duck
    rig.adapter.reconcileSync()
    #expect(rig.log.reasons == [.volumeChangedByUser], "\(rig.log.reasons)")
    #expect(!rig.adapter.isOwned)
    #expect(rig.fake.currentVolume == 30)
}

@Test func aSwitchToInstantMidDuckResumesAtTheUsersVolume() {
    // Instant's restore only presses play. A cut-short fade finished as an
    // instant pause must hand the user's volume back first.
    let rig = cutShortRig { adapter, _ in
        adapter.restore()
        adapter.mode = .instant
        adapter.duck(source: "tap")
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(rig.fake.state == .paused)
    rig.adapter.restoreSync()
    #expect(rig.fake.state == .playing)
    #expect(rig.fake.currentVolume == userVolume)
}

@Test func aModeSwitchMidDuckFinishesTheDuckTheNewModesWay() {
    // The mode is a live setting. A cut-short fade finished after a switch to
    // Mute-only must mute, not pause.
    let rig = cutShortRig { adapter, _ in
        adapter.restore()
        adapter.mode = .muteOnly
        adapter.duck(source: "tap")
    }
    settle(rig)
    #expect(rig.adapter.isOwned)
    #expect(pauses(rig.fake) == 0, "\(rig.fake.calls)")
    #expect(rig.fake.state == .playing)
    #expect(rig.fake.currentVolume == 0)
    rig.adapter.restoreSync()
    #expect(!rig.adapter.isOwned)
    #expect(rig.fake.currentVolume == userVolume)
}

// MARK: - Every order of ticks

/// SplitMix64: a seeded generator. A seed fixes the ticks and where they land
/// in the fade; thread timing can still differ between runs.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Test(arguments: 0..<8)
func anyMixOfTicksInsideTheFadeOutStillEndsAtTheUsersVolume(seed: Int) {
    // Random quiet/loud/reconcile ticks at a random point of the fade-out.
    // Whatever happens in between, two things must hold: a loud end leaves
    // Spotify paused and owned, and the quiet after it gives back exactly the
    // user's volume - never a part-faded one, and never more than it.
    var rng = SeededRandom(state: UInt64(seed))
    let threshold = Int.random(in: 5...75, using: &rng)
    let ops = (0..<Int.random(in: 1...6, using: &rng)).map { _ in Int.random(in: 0..<3, using: &rng) }
    let rig = cutShortRig(threshold: threshold, fadeIn: 0.1) { adapter, _ in
        for op in ops {
            switch op {
            case 0: adapter.restore()
            case 1: adapter.duck(source: "tap")
            default: adapter.reconcile()
            }
        }
    }
    let context = "seed \(seed), threshold \(threshold), ops \(ops)"

    // Loud: the engine keeps ducking until Spotify is paused.
    let loud = waitUntil {
        rig.adapter.duck(source: "tap")
        Thread.sleep(forTimeInterval: 0.05)
        return rig.adapter.isOwned && rig.fake.state == .paused
    }
    settle(rig)
    #expect(loud, "never settled paused: \(context)")
    #expect(rig.fake.currentVolume == 0, "\(context)")

    // Quiet: the engine keeps restoring until we let go.
    let quiet = waitUntil {
        rig.adapter.restore()
        Thread.sleep(forTimeInterval: 0.05)
        return !rig.adapter.isOwned
    }
    settle(rig)
    #expect(quiet, "never let go: \(context)")
    #expect(rig.fake.state == .playing, "\(context)")
    #expect(rig.fake.currentVolume == userVolume, "\(context)")
    #expect(rig.fake.volumesSet.allSatisfy { $0 <= userVolume }, "\(context)")
}
