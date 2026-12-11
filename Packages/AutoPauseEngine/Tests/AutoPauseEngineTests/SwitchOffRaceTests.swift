import Foundation
import Testing
@testable import AutoPauseEngine

// The switch-off restore must land after any duck from a tick that was already
// running. Queued from the caller's thread, it could land first; the duck then
// superseded it and no tick was left to undo the pause.
//
// These tests run ticks on the controller's real engine queue and drain both
// queues in order (engine, then adapter), so they see what production sees.

/// Poll that is always loud and runs a hook inside the tick, after the tick's
/// first `enabled` check. The hook stands in for the user moving the switch.
private final class HookPoll: RefreshingDetector, @unchecked Sendable {
    let name = "hook-poll"
    var filter = SourceFilter()
    var latestSignal: AudioSignal? { AudioSignal(isActive: true, rms: nil) }
    var onRefresh: (() -> Void)?
    func start() {}
    func stop() {}
    func refresh() -> AudioSignal {
        let hook = onRefresh
        onRefresh = nil
        hook?()
        return AudioSignal(isActive: true, rms: nil)
    }
}

private func makeController(
    _ fake: FakeSpotifyControl, dispatch: AdapterDispatch, poll: HookPoll = HookPoll()
) -> AutoPauseController {
    let adapter = SpotifyFadeAdapter(control: fake, mode: .instant)
    adapter.rereadDelay = 0
    let controller = AutoPauseController(poll: poll, tap: nil, adapter: adapter)
    controller.fusion = FusionState(activeDuration: 0, quietDuration: 0)
    controller.adapterDispatch = dispatch
    controller.onEvent = { _ in }
    return controller
}

/// Wait for everything already queued: engine work first (it can queue adapter
/// work), then the adapter queue.
private func settle(_ controller: AutoPauseController) {
    controller.queue.sync {}
    controller.adapter.queue.sync {}
}

/// What `SonarEngineHost.apply` does on a switch-off.
private func switchOff(_ controller: AutoPauseController) {
    let wasEnabled = controller.enabled
    controller.enabled = false
    if wasEnabled || controller.adapter.isOwned {
        controller.restoreAfterSwitchOff()
    }
}

// MARK: - Off then on inside one tick

@Test(arguments: [AdapterDispatch.onAdapterQueue, .onEngineQueue])
func offThenOnInsideATickDoesNotLeaveSpotifyPaused(dispatch: AdapterDispatch) {
    // The tick passes its first check, the user switches off and on, and the
    // second check sees "on", so the tick ducks. The restore queued by the
    // switch-off must run after that duck and play the music again.
    let fake = FakeSpotifyControl()
    let poll = HookPoll()
    let controller = makeController(fake, dispatch: dispatch, poll: poll)
    poll.onRefresh = {
        switchOff(controller)
        controller.enabled = true
    }

    controller.queue.sync { controller.tick() }
    settle(controller)

    let pause = fake.calls.firstIndex(of: "pause")
    let play = fake.calls.lastIndex(of: "play")
    #expect(pause != nil, "the race did not happen: the tick never ducked (\(fake.calls))")
    #expect(play != nil && pause! < play!, "the duck was not undone: \(fake.calls)")
    #expect(fake.state == .playing)
    #expect(!controller.adapter.isOwned)
}

// MARK: - Plain switch-off

@Test(arguments: [AdapterDispatch.onAdapterQueue, .onEngineQueue])
func switchingOffWhileDuckedPlaysTheMusicAgain(dispatch: AdapterDispatch) {
    let fake = FakeSpotifyControl()
    let controller = makeController(fake, dispatch: dispatch)
    controller.queue.sync { controller.tick() }
    settle(controller)
    #expect(fake.state == .paused)
    #expect(controller.adapter.isOwned)

    switchOff(controller)
    settle(controller)

    #expect(fake.state == .playing)
    #expect(!controller.adapter.isOwned)
}

@Test func switchingOffNeverResumesMusicTheUserPaused() {
    // The restore is queued on every switch-off, ducked or not. It must stay a
    // no-op when Sonar paused nothing, or switching off would start music the
    // user had stopped.
    let fake = FakeSpotifyControl()
    fake.state = .paused
    let controller = makeController(fake, dispatch: .onAdapterQueue)
    controller.queue.sync { controller.tick() }
    settle(controller)
    #expect(!controller.adapter.isOwned)

    switchOff(controller)
    settle(controller)

    #expect(fake.state == .paused)
    #expect(!fake.calls.contains("play"), "switch-off pressed play: \(fake.calls)")
}

@Test func aSwitchOffQueuedBehindABusyTickWaitsForIt() {
    // A tick is stuck mid-way (a slow detector scan) when the user switches
    // off. The restore must not overtake it: it has to sit behind the tick on
    // the engine queue.
    let fake = FakeSpotifyControl()
    let poll = HookPoll()
    let controller = makeController(fake, dispatch: .onAdapterQueue, poll: poll)
    let tickEntered = DispatchSemaphore(value: 0)
    let releaseTick = DispatchSemaphore(value: 0)
    poll.onRefresh = {
        tickEntered.signal()
        releaseTick.wait()
    }
    controller.queue.async { controller.tick() }
    tickEntered.wait()

    // Switch-off lands while the tick is blocked, and Auto-Pause is turned
    // back on before the tick resumes, so the tick still ducks.
    switchOff(controller)
    controller.enabled = true
    // Give a misplaced restore every chance to run first.
    controller.adapter.queue.sync {}
    #expect(!fake.calls.contains("play"), "the restore ran before the tick finished: \(fake.calls)")

    releaseTick.signal()
    settle(controller)

    #expect(fake.calls.contains("pause"))
    #expect(fake.state == .playing)
    #expect(!controller.adapter.isOwned)
}

// MARK: - A switch at a random moment

/// Busy-wait, so the switch can land at any point of a tick.
private func spin(_ microseconds: Int) {
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(microseconds) * 1_000
    while DispatchTime.now().uptimeNanoseconds < end {}
}

@Test func aSwitchOffAtAnyMomentOfATickEndsWithTheMusicPlaying() {
    // Each round runs one tick that takes a while (a slow detector scan) and
    // flips the switch from this thread at a random moment: before, during or
    // after that tick. Half the rounds switch straight back on. Whatever the
    // timing, once the queues settle with no tick left to run, Spotify must be
    // playing and owned by nobody: nothing remains that could undo a pause.
    var racedRounds = 0
    for round in 0..<300 {
        let fake = FakeSpotifyControl()
        let poll = HookPoll()
        let controller = makeController(fake, dispatch: .onAdapterQueue, poll: poll)
        poll.onRefresh = { spin(200) }
        let backOn = Bool.random()

        controller.queue.async { controller.tick() }
        spin(Int.random(in: 0..<300))
        switchOff(controller)
        if backOn { controller.enabled = true }
        settle(controller)

        if fake.calls.contains("pause") { racedRounds += 1 }
        #expect(fake.state == .playing, "round \(round) (back on: \(backOn)): left paused: \(fake.calls)")
        #expect(!controller.adapter.isOwned, "round \(round): still owned after the switch-off")
    }
    // Rounds where the tick paused before or despite the switch are the ones
    // that test anything. Without them this test proves nothing.
    #expect(racedRounds > 0, "no tick ever paused, so no race was exercised")
}
