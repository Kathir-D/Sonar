@testable import AutoPauseEngine

extension AutoPauseController {
    /// One tick on the engine queue, as the timer runs it in the app.
    ///
    /// Use this when the test also changes `enabled`: its reset is queued on
    /// the engine queue, and a tick on the test thread would race with it.
    func tickOnEngineQueue() {
        queue.sync { tick() }
    }
}
