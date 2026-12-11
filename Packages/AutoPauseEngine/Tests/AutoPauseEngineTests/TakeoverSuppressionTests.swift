import Foundation
import Testing
@testable import AutoPauseEngine

/// The user takes over while another app is still loud: they press play, or
/// they move the volume. Sonar must then leave Spotify alone until the room
/// goes quiet (`suppressDuckUntilQuiet`).
///
/// The app runs adapter work on the adapter's own queue (`.onAdapterQueue`).
/// There, one tick queues a reconcile and then a duck, and the reconcile sets
/// the flag only when it runs. So every rule here runs in both dispatch modes.

// MARK: - Fixtures

enum Takeover: String, Sendable, CaseIterable {
    /// `tell application "Spotify" to play`
    case play
    /// The user moves Spotify's volume slider.
    case volume

    var reason: RelinquishReason {
        switch self {
        case .play: .manuallyResumed
        case .volume: .volumeChangedByUser
        }
    }

    func apply(to fake: FakeSpotifyControl) {
        switch self {
        case .play: fake.state = .playing
        case .volume: fake.currentVolume = fake.currentVolume == 35 ? 36 : 35
        }
    }
}

struct TakeoverCase: Sendable, CustomTestStringConvertible {
    let dispatch: AdapterDispatch
    let mode: DuckMode
    let takeover: Takeover

    var testDescription: String {
        "\(dispatch == .onAdapterQueue ? "adapterQueue" : "engineQueue")/\(mode.rawValue)/\(takeover.rawValue)"
    }

    /// Mute-only never pauses, so "playing" is not a takeover in that mode.
    static let all: [TakeoverCase] = [AdapterDispatch.onEngineQueue, .onAdapterQueue].flatMap { dispatch in
        DuckMode.allCases.flatMap { mode in
            Takeover.allCases
                .filter { !(mode == .muteOnly && $0 == .play) }
                .map { TakeoverCase(dispatch: dispatch, mode: mode, takeover: $0) }
        }
    }
}

private final class Harness {
    let fake = FakeSpotifyControl()
    let log = EngineEventLog()
    let poll = RecordingPoll()
    let controller: AutoPauseController

    init(mode: DuckMode, dispatch: AdapterDispatch) {
        let adapter = SpotifyFadeAdapter(
            control: fake, mode: mode, fadeOutDuration: 0, fadeInDuration: 0)
        adapter.rereadDelay = 0
        adapter.fadeStepInterval = 0.01
        controller = AutoPauseController(poll: poll, tap: nil, adapter: adapter)
        controller.fusion = FusionState(activeDuration: 0, quietDuration: 0)
        controller.reconcileInterval = 0
        controller.adapterDispatch = dispatch
        controller.onEvent = { [log] in log.record($0) }
    }

    var adapter: SpotifyFadeAdapter { controller.adapter }

    /// One tick, then wait for any adapter work it queued.
    func tick(loud: Bool) {
        poll.signal = AudioSignal(isActive: loud, rms: nil)
        controller.tick()
        adapter.drainQueueForTesting()
    }

    /// Duck, then let the user take over while the room is still loud.
    func duckThenTakeOver(_ takeover: Takeover) {
        tick(loud: true)
        #expect(adapter.isOwned, "setup: the first loud tick must duck")
        takeover.apply(to: fake)
        fake.resetCalls()
        tick(loud: true)
    }

    /// Sonar paused or muted Spotify in the calls since the last reset.
    var reDucked: Bool {
        fake.calls.contains("pause") || fake.volumesSet.contains(0)
    }
}

// MARK: - The full episode, every dispatch × mode × takeover

@Test(arguments: TakeoverCase.all)
func takeoverWhileLoudSuppressesUntilQuietThenTheNextEpisodeDucks(_ c: TakeoverCase) {
    let h = Harness(mode: c.mode, dispatch: c.dispatch)

    h.duckThenTakeOver(c.takeover)
    #expect(h.log.events.contains(.relinquished(c.takeover.reason)), "got \(h.log.events)")
    #expect(!h.adapter.isOwned)
    #expect(h.controller.isSuppressingDuckForTesting)
    #expect(!h.reDucked, "the takeover tick overrode the user: \(h.fake.calls)")

    // The room stays loud for a while: still hands off.
    let stateAfterTakeover = h.fake.state
    let volumeAfterTakeover = h.fake.currentVolume
    h.fake.resetCalls()
    for _ in 0..<10 { h.tick(loud: true) }
    #expect(!h.reDucked, "a later loud tick overrode the user: \(h.fake.calls)")
    #expect(h.fake.state == stateAfterTakeover)
    #expect(h.fake.currentVolume == volumeAfterTakeover)
    #expect(!h.adapter.isOwned)

    // Quiet ends the episode. Sonar does not touch what the user chose.
    h.fake.resetCalls()
    h.tick(loud: false)
    #expect(!h.controller.isSuppressingDuckForTesting)
    #expect(!h.fake.calls.contains("play"))
    #expect(h.fake.volumesSet.isEmpty)

    // A new loud episode is a new decision: duck if there is music to duck.
    let musicIsPlaying = h.fake.state == .playing
    h.fake.resetCalls()
    h.tick(loud: true)
    if musicIsPlaying {
        #expect(h.adapter.isOwned, "the next episode did not duck: \(h.fake.calls)")
        #expect(h.reDucked)
    } else {
        // A volume takeover in a pause mode leaves Spotify paused: nothing to duck.
        #expect(!h.adapter.isOwned)
        #expect(h.log.events.contains(.skippedNotPlaying))
    }
}

// MARK: - Other ways ownership ends do not suppress

/// Only the user acting on Spotify while it is loud is a takeover. A Spotify
/// restart is not: the new instance is playing over the loud app, so the next
/// loud tick must duck it.
@Test(arguments: [AdapterDispatch.onEngineQueue, .onAdapterQueue])
func aSpotifyRestartWhileLoudIsDuckedAgain(_ dispatch: AdapterDispatch) {
    let h = Harness(mode: .instant, dispatch: dispatch)
    h.tick(loud: true)
    #expect(h.adapter.isOwned)

    h.fake.pid = 5678
    h.fake.state = .playing
    h.tick(loud: true)  // reconcile relinquishes, the duck behind it ducks the new instance
    #expect(h.log.events.contains(.relinquished(.pidChanged)))
    #expect(!h.controller.isSuppressingDuckForTesting)
    #expect(h.adapter.isOwned)
    #expect(h.fake.state == .paused)
}

@Test(arguments: [AdapterDispatch.onEngineQueue, .onAdapterQueue])
func spotifyQuittingWhileLoudDoesNotSuppressTheNextLaunch(_ dispatch: AdapterDispatch) {
    let h = Harness(mode: .instant, dispatch: dispatch)
    h.tick(loud: true)
    h.fake.pid = nil
    h.tick(loud: true)
    #expect(h.log.events.contains(.relinquished(.playerGone)))
    #expect(!h.controller.isSuppressingDuckForTesting)

    h.fake.pid = 4321
    h.fake.state = .playing
    h.tick(loud: true)
    #expect(h.adapter.isOwned)
    #expect(h.fake.state == .paused)
}

// MARK: - Things that end an episode early also end the suppression

@Test(arguments: [AdapterDispatch.onEngineQueue, .onAdapterQueue])
func switchingAutoPauseOffAndOnEndsTheSuppression(_ dispatch: AdapterDispatch) {
    let h = Harness(mode: .instant, dispatch: dispatch)
    h.duckThenTakeOver(.play)
    #expect(h.controller.isSuppressingDuckForTesting)

    h.controller.enabled = false
    h.controller.drainEngineQueueForTesting()
    #expect(!h.controller.isSuppressingDuckForTesting)

    // Off: loud ticks do nothing at all.
    h.fake.resetCalls()
    h.tick(loud: true)
    #expect(h.fake.calls.isEmpty)

    // Back on, still loud: a fresh episode, so Sonar ducks again.
    h.controller.enabled = true
    h.controller.drainEngineQueueForTesting()
    h.tick(loud: true)
    #expect(h.adapter.isOwned)
    #expect(h.fake.state == .paused)
}

@Test(arguments: [AdapterDispatch.onEngineQueue, .onAdapterQueue])
func stoppingTheEngineEndsTheSuppression(_ dispatch: AdapterDispatch) {
    let h = Harness(mode: .instant, dispatch: dispatch)
    h.duckThenTakeOver(.play)
    #expect(h.controller.isSuppressingDuckForTesting)

    h.controller.stop()
    #expect(!h.controller.isSuppressingDuckForTesting)
    h.controller.fusion = FusionState(activeDuration: 0, quietDuration: 0)
    h.tick(loud: true)
    #expect(h.adapter.isOwned)
}

/// A hold tick (fusion still deciding) is not quiet: it must not end the
/// suppression, or a short dip in the loud app's audio would let Sonar fight
/// the user again.
@Test(arguments: [AdapterDispatch.onEngineQueue, .onAdapterQueue])
func aShortDipThatNeverReachesQuietKeepsTheSuppression(_ dispatch: AdapterDispatch) {
    let h = Harness(mode: .instant, dispatch: dispatch)
    h.duckThenTakeOver(.play)

    h.controller.fusion = FusionState(activeDuration: 0, quietDuration: 60)
    h.fake.resetCalls()
    h.tick(loud: false)  // hold: quiet has not lasted 60 s
    h.tick(loud: true)
    h.tick(loud: true)
    #expect(h.controller.isSuppressingDuckForTesting)
    #expect(!h.reDucked, "a dip shorter than the quiet dwell ended the takeover: \(h.fake.calls)")
    #expect(h.fake.state == .playing)
}

// MARK: - The queued duck checks the flag when it runs

/// Blocks the adapter's serial queue until `release()`, so a test can line
/// up work behind it exactly as a busy tick does.
private final class QueueGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)

    /// Uses a neutral hook rather than `duck()`, so a broken duck check makes
    /// the tests fail rather than hang, and the gate leaves no adapter state.
    func block(_ adapter: SpotifyFadeAdapter) throws {
        adapter.enqueueForTesting { [self] in
            entered.signal()
            _ = semaphore.wait(timeout: .now() + 5)
        }
        try #require(entered.wait(timeout: .now() + 5) == .success, "the adapter queue never reached the gate")
    }

    func release() { semaphore.signal() }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

@Test func aQueuedDuckReadsItsCheckWhenItRunsNotWhenItIsQueued() throws {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .instant)
    adapter.rereadDelay = 0
    let gate = QueueGate()
    try gate.block(adapter)

    let mayDuck = Flag(true)
    adapter.duck(source: "tap") { mayDuck.value }
    mayDuck.value = false  // changes after the duck is queued, before it runs
    gate.release()
    adapter.drainQueueForTesting()

    #expect(!fake.calls.contains("pause"))
    #expect(fake.state == .playing)
    #expect(!adapter.isOwned)
}

/// Several loud ticks pile up behind a slow AppleEvent while the user presses
/// play. Every duck in that backlog must see the takeover, not only the first.
@Test func aBacklogOfQueuedDucksAllYieldToTheTakeover() throws {
    let h = Harness(mode: .fadeAndPause, dispatch: .onAdapterQueue)
    h.tick(loud: true)
    #expect(h.adapter.isOwned)

    let gate = QueueGate()
    try gate.block(h.adapter)
    h.fake.state = .playing
    h.fake.resetCalls()
    for _ in 0..<5 { h.controller.tick() }  // reconcile + duck, five times, all queued
    gate.release()
    h.adapter.drainQueueForTesting()

    #expect(h.log.events.contains(.relinquished(.manuallyResumed)))
    #expect(!h.fake.calls.contains("pause"), "a queued duck overrode the user: \(h.fake.calls)")
    #expect(h.fake.state == .playing)
    #expect(!h.adapter.isOwned)
}

/// The room goes quiet and loud again while the adapter is busy. The quiet
/// tick cleared the flag, so the duck queued by the new loud tick must run.
@Test func aDuckQueuedAfterQuietClearedTheFlagStillRuns() throws {
    let h = Harness(mode: .instant, dispatch: .onAdapterQueue)
    h.duckThenTakeOver(.play)
    #expect(h.controller.isSuppressingDuckForTesting)

    let gate = QueueGate()
    try gate.block(h.adapter)
    h.poll.signal = AudioSignal(isActive: false, rms: nil)
    h.controller.tick()  // quiet: clears the flag, queues a restore (a no-op: not owned)
    h.poll.signal = AudioSignal(isActive: true, rms: nil)
    h.controller.tick()  // new episode: queues a duck
    gate.release()
    h.adapter.drainQueueForTesting()

    #expect(h.adapter.isOwned)
    #expect(h.fake.state == .paused)
}

/// New sound arrives while a restore is fading back in. The duck stops the
/// fade and releases ownership, so the reconcile queued in the same tick finds
/// nothing owned and cannot read Sonar's own play as a takeover. The queued
/// duck must therefore still run.
@Test func aLoudTickDuringAFadeInStillDucksOnTheAdapterQueue() {
    let fake = FakeSpotifyControl()
    fake.currentVolume = 80
    let log = EngineEventLog()
    let poll = RecordingPoll()
    let adapter = SpotifyFadeAdapter(
        control: fake, mode: .fadeAndPause, fadeOutDuration: 0, fadeInDuration: 0.6)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.02
    let controller = AutoPauseController(poll: poll, tap: nil, adapter: adapter)
    controller.fusion = FusionState(activeDuration: 0, quietDuration: 0)
    controller.reconcileInterval = 0
    controller.adapterDispatch = .onAdapterQueue
    controller.onEvent = { log.record($0) }

    poll.signal = AudioSignal(isActive: true, rms: nil)
    controller.tick()
    adapter.drainQueueForTesting()
    #expect(adapter.isOwned)

    // Part-way up the fade-in, the room is loud again. The tick runs from the
    // fade itself so it lands while the restore is in flight.
    var fired = false
    fake.volumeSetHook = { volume in
        guard !fired, volume >= 30 else { return }
        fired = true
        poll.signal = AudioSignal(isActive: true, rms: nil)
        controller.tick()  // queues reconcile + duck behind the running restore
    }
    poll.signal = AudioSignal(isActive: false, rms: nil)
    controller.tick()  // quiet: queues the restore
    adapter.drainQueueForTesting()  // the restore, interrupted
    adapter.drainQueueForTesting()  // the reconcile and duck it queued
    fake.volumeSetHook = nil

    #expect(fired)
    #expect(!log.events.contains(.relinquished(.manuallyResumed)), "Sonar's own play read as a takeover: \(log.events)")
    #expect(!controller.isSuppressingDuckForTesting)
    #expect(adapter.isOwned)
    #expect(fake.state == .paused)
}

/// The controller goes away (the app tears the engine down) with a duck still
/// in the queue. Nobody is left to decide, so the duck must not run.
@Test func aDuckQueuedByAControllerThatNoLongerExistsDoesNotRun() throws {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .instant)
    adapter.rereadDelay = 0
    let gate = QueueGate()
    try gate.block(adapter)

    weak var weakController: AutoPauseController?
    do {
        let poll = RecordingPoll()
        poll.signal = AudioSignal(isActive: true, rms: nil)
        let controller = AutoPauseController(poll: poll, tap: nil, adapter: adapter)
        controller.fusion = FusionState(activeDuration: 0, quietDuration: 0)
        controller.adapterDispatch = .onAdapterQueue
        controller.tick()  // queues a duck behind the gate
        weakController = controller
    }
    #expect(weakController == nil, "test setup: the controller must be gone")

    gate.release()
    adapter.drainQueueForTesting()
    #expect(!fake.calls.contains("pause"))
    #expect(fake.state == .playing)
}
