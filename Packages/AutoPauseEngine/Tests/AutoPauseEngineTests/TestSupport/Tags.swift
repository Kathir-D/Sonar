import Testing

extension Tag {
    /// Reads the real machine (Core Audio devices, the process list). These
    /// assert only what holds on every Mac, so they also run on CI.
    @Tag static var liveSystem: Self
    /// Needs an audio device, a TCC grant or sound playing. Opt-in through an
    /// environment variable, so these are skipped on CI.
    @Tag static var hardware: Self
}
