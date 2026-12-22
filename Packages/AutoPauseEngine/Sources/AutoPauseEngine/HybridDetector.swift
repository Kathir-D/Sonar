import Foundation

/// A single loudness/activity observation from either detector.
public struct AudioSignal: Sendable, Equatable {
    /// True when the observed app is currently producing audio.
    public var isActive: Bool
    /// RMS loudness 0...1 when known (tap detector); nil for poll detector.
    public var rms: Float?
    /// When the observation was made.
    public var at: Date
    /// When the detector last actually heard sound, if it knows.
    ///
    /// The tap holds `isActive` through short gaps (a breath between words, a
    /// cut in a timeline) so one pause in a sentence does not reset the loud
    /// streak. That hold must not also delay the resume: the quiet countdown is
    /// measured from this moment, not from when the hold ran out, so the
    /// configured resume delay is the delay the user actually gets.
    public var lastLoudAt: Date?
    /// When the current run of sound started, if the detector knows it. Short
    /// gaps are bridged, so this is the first loud sample of the run. Fusion
    /// counts the trigger delay from here, not from the tick that noticed it.
    public var loudSince: Date?

    public init(
        isActive: Bool,
        rms: Float? = nil,
        at: Date = Date(),
        lastLoudAt: Date? = nil,
        loudSince: Date? = nil
    ) {
        self.isActive = isActive
        self.rms = rms
        self.at = at
        self.lastLoudAt = lastLoudAt
        self.loudSince = loudSince
    }
}

/// Common interface for the two detection backends.
///
/// - Poll: `IsRunningOutput` process scan, no permissions, coarse.
/// - Tap: CoreAudio tap RMS, needs Audio Capture permission, fine-grained.
///
/// Full implementations land in tasks 5 (poll, SmartPause MIT port) and
/// 6 (tap, clean-room from Apple docs).
public protocol HybridDetector: Sendable {
    /// Human-readable backend name, e.g. "poll" or "tap".
    var name: String { get }
    /// Latest observation, or nil if the backend has no data yet.
    var latestSignal: AudioSignal? { get }
    /// Start producing observations.
    func start()
    /// Stop producing observations and release system resources.
    func stop()
}

/// A detector the engine asks to re-scan on its own tick.
///
/// The poll backend is polled this way, but only while the tap cannot decide:
/// a process scan costs much more than the tap. The tap backend pushes instead,
/// so it stays on plain `HybridDetector`.
public protocol RefreshingDetector: HybridDetector {
    /// Schedule a re-scan when one is due and return the last result, or nil
    /// when no scan has finished since the start or the last `suspend()`.
    func refresh() -> AudioSignal?
    /// Drop the last result, and the result of a scan still running, because
    /// nobody will refresh them for a while. Cheap, so it is safe every tick.
    func suspend()
    /// User source-selection rules, applied while refreshing.
    var filter: SourceFilter { get set }
}
