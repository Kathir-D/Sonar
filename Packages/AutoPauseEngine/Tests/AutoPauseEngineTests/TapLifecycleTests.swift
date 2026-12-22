import Foundation
import Testing
@testable import AutoPauseEngine

// The tap runs only while Auto-Pause is on. A tap that kept running while it
// was off held the Mac awake for days. No test here builds a real tap: the
// controller's calls are recorded instead.

private func makeController(enabled: Bool) -> (AutoPauseController, Locked<[Bool]>) {
    let adapter = SpotifyFadeAdapter(control: FakeSpotifyControl(), mode: .instant)
    let controller = AutoPauseController(poll: RecordingPoll(), tap: nil, adapter: adapter)
    // No tick has to run for these tests.
    controller.tickInterval = 60
    controller.enabled = enabled
    let calls = Locked<[Bool]>([])
    controller.setTapRunning = { run in calls.withLock { $0.append(run) } }
    return (controller, calls)
}

@Test func startingWithAutoPauseOffDoesNotStartTheTap() {
    let (controller, calls) = makeController(enabled: false)
    controller.start()
    defer { controller.stop() }
    #expect(calls.value == [])

    controller.enabled = true
    #expect(calls.value == [true], "switching on must start the tap")
}

@Test func switchingOffReleasesTheTapAndOnStartsItAgain() {
    let (controller, calls) = makeController(enabled: true)
    controller.start()
    defer { controller.stop() }
    controller.enabled = false
    controller.enabled = true
    #expect(calls.value == [true, false, true])
}

@Test func applyingTheSameValueDoesNotRestartTheTap() {
    // Every slider change applies all preferences, `enabled` included.
    let (controller, calls) = makeController(enabled: true)
    controller.start()
    defer { controller.stop() }
    controller.enabled = true
    #expect(calls.value == [true])
}

@Test func theSwitchDoesNotTouchTheTapUnlessTheEngineRuns() {
    // The app applies preferences before it starts the engine.
    let (controller, calls) = makeController(enabled: true)
    controller.enabled = false
    controller.enabled = true
    #expect(calls.value == [])

    controller.start()
    controller.stop()
    controller.enabled = false
    controller.enabled = true
    #expect(calls.value == [true, false])
}

@Test func theTapStartsBeforeATickCanSeeAutoPauseOn() {
    // Otherwise a tick between the two lets poll decide, and poll reads an app
    // that only holds the output open as loud.
    let (controller, _) = makeController(enabled: false)
    let enabledAtStart = Locked<Bool?>(nil)
    controller.setTapRunning = { [weak controller] run in
        if run { enabledAtStart.value = controller?.enabled }
    }
    controller.start()
    defer { controller.stop() }
    controller.enabled = true
    #expect(enabledAtStart.value == false)
}
