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
    /// Runs once, inside the next refresh. Set it before the tick is queued.
    let onRefresh = Locked<(() -> Void)?>(nil)
    func start() {}
    func stop() {}
    func suspend() {}
    func refresh() -> AudioSignal? {
        let hook = onRefresh.withLock { h in defer { h = nil }; return h }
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

/// Wait for everything queued: engine work first (it can queue adapter work),
/// then the adapter queue.
private func settle(_ controller: AutoPauseController) {
    controller.waitUntilIdleForTesting()
}

/// What `SonarEngineHost.apply` does on a switch-off. Keep in sync with it.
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
    // The switch runs on the engine thread here, not on main as in the app.
    // That does not matter: what counts is that the restore is queued while
    // the tick is still running, so it lands behind the tick in FIFO order.
    poll.onRefresh.value = {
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

@Test func aSwitchOffQueuedBehindABusyTickWaitsForIt() throws {
    // A tick is stuck mid-way (a slow detector scan) when the user switches
    // off and on from another thread. The restore must not overtake the tick:
    // it has to sit behind it on the engine queue, or the tick's duck lands
    // last and nothing undoes it.
    let fake = FakeSpotifyControl()
    let poll = HookPoll()
    let controller = makeController(fake, dispatch: .onAdapterQueue, poll: poll)
    let tickEntered = DispatchSemaphore(value: 0)
    let releaseTick = DispatchSemaphore(value: 0)
    poll.onRefresh.value = {
        tickEntered.signal()
        _ = releaseTick.wait(timeout: .now() + 5)
    }
    controller.queue.async { controller.tick() }
    try #require(tickEntered.wait(timeout: .now() + 5) == .success, "the tick never started")

    // Switch-off lands while the tick is blocked, and Auto-Pause is turned
    // back on before the tick resumes, so the tick still ducks.
    switchOff(controller)
    controller.enabled = true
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
    // flips the switch from this thread at a different moment: before, during
    // or after that tick. Every other round switches straight back on. The
    // schedule is fixed, so a failing round names the delay to reproduce. Whatever the
    // timing, once the queues settle with no tick left to run, Spotify must be
    // playing and owned by nobody: nothing remains that could undo a pause.
    var pausedRounds = 0
    for round in 0..<300 {
        let fake = FakeSpotifyControl()
        let poll = HookPoll()
        let controller = makeController(fake, dispatch: .onAdapterQueue, poll: poll)
        poll.onRefresh.value = { spin(200) }
        let backOn = round % 2 == 1
        // 0...299 µs, each delay once, spread over the rounds.
        let delay = (round * 7) % 300

        controller.queue.async { controller.tick() }
        spin(delay)
        switchOff(controller)
        if backOn { controller.enabled = true }
        settle(controller)

        if fake.calls.contains("pause") { pausedRounds += 1 }
        #expect(fake.state == .playing, "round \(round) (delay \(delay) µs, back on: \(backOn)): left paused: \(fake.calls)")
        #expect(!controller.adapter.isOwned, "round \(round): still owned after the switch-off")
    }
    // Only rounds where the tick paused can fail. If none did, this test
    // checked nothing.
    #expect(pausedRounds > 0, "no tick ever paused, so nothing was checked")
}
