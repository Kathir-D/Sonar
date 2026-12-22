import Foundation

/// Fusion decision for one evaluation tick.
public enum FusionDecision: Sendable, Equatable {
    /// Another app is loud: candidate for fade + pause.
    case candidate(source: String)
    /// All quiet long enough: candidate for resume (the adapter still
    /// applies the Spotify-state veto before touching playback).
    case quiet
    /// Hold current state.
    case hold
}

/// OR-active / AND-quiet fusion state machine.
///
/// Rule: either detector loud continuously for >= activeDuration becomes a
/// pause candidate; both detectors quiet continuously for >= quietDuration
/// becomes a resume candidate. Any loud sample resets the quiet streak and
/// vice versa. Pure value type with injected `now` — fully unit-testable.
public struct FusionState: Sendable {
    /// Seconds a signal must stay loud before it becomes a candidate.
    public var activeDuration: TimeInterval
    /// Seconds all signals must stay quiet before resume.
    public var quietDuration: TimeInterval

    private var loudSince: Date?
    private var quietSince: Date?
    /// Whether the tap was loud on the last loud tick. Only then is the tap's
    /// last-loud time fresh enough to start the quiet clock from; after a
    /// poll-only stretch it can be minutes old and would skip the resume delay.
    private var loudWasTap = false
    /// When the last evaluation ran. A sound onset is credited only if it is
    /// newer: an older one belongs to time this state was not watching, such as
    /// a sound that was already playing when Auto-Pause was switched on.
    private var lastEvaluatedAt: Date?

    /// Sound the tap must have measured, first loud sample to last, before the
    /// streak can count as loud. The tap reports a single loud block (a click)
    /// as active for its whole gap bridge, which is longer than a short trigger
    /// delay. Capped at `activeDuration`, so a delay of 0 still means "first
    /// sample".
    static let minimumHeard: TimeInterval = 0.05

    /// Start of the current loud streak, if any (diagnostics countdowns).
    public var loudStreakStart: Date? { loudSince }
    /// Start of the current quiet streak, if any (diagnostics countdowns).
    public var quietStreakStart: Date? { quietSince }

    public init(activeDuration: TimeInterval = 1.0, quietDuration: TimeInterval = 3.0) {
        self.activeDuration = activeDuration
        self.quietDuration = quietDuration
    }

    /// Evaluate current detector signals at `now`.
    public mutating func evaluate(poll: AudioSignal?, tap: AudioSignal?, now: Date = Date()) -> FusionDecision {
        let pollLoud = poll?.isActive == true
        let tapLoud = tap?.isActive == true
        defer { lastEvaluatedAt = now }
        if pollLoud || tapLoud {
            quietSince = nil
            loudWasTap = tapLoud
            if loudSince == nil {
                if tapLoud, let onset = tap?.loudSince, let last = lastEvaluatedAt,
                    onset > last, onset <= now {
                    loudSince = onset
                } else {
                    loudSince = now
                }
            }
            guard now.timeIntervalSince(loudSince!) >= activeDuration else { return .hold }
            if !pollLoud, let onset = tap?.loudSince, let heard = tap?.lastLoudAt,
                heard.timeIntervalSince(onset) < min(activeDuration, Self.minimumHeard) {
                return .hold
            }
            switch (pollLoud, tapLoud) {
            case (true, true): return .candidate(source: "poll+tap")
            case (true, false): return .candidate(source: "poll")
            case (false, true): return .candidate(source: "tap")
            case (false, false): return .hold // unreachable
            }
        } else {
            loudSince = nil
            if quietSince == nil {
                // Count the quiet from the last moment sound was actually
                // heard, when the detector knows it. The tap bridges short gaps
                // before it reports quiet; starting the clock only then would add
                // that bridge on top of the user's resume delay every time.
                if loudWasTap, let heard = tap?.lastLoudAt, heard <= now {
                    quietSince = heard
                } else {
                    quietSince = now
                }
            }
            guard now.timeIntervalSince(quietSince!) >= quietDuration else { return .hold }
            return .quiet
        }
    }

    /// When the running streak reaches its delay, or nil if that has passed.
    public func nextDeadline(after now: Date = Date()) -> Date? {
        let deadline = loudSince?.addingTimeInterval(activeDuration)
            ?? quietSince?.addingTimeInterval(quietDuration)
        guard let deadline, deadline > now else { return nil }
        return deadline
    }

    /// The tap measured nothing for a while (a rebuild). Its last-loud time is
    /// from before that gap, so the next quiet streak must not start there.
    public mutating func tapWasInterrupted() {
        loudWasTap = false
    }

    /// Reset both streaks (mode change, enable/disable, sleep/wake).
    public mutating func reset() {
        loudSince = nil
        quietSince = nil
        loudWasTap = false
        lastEvaluatedAt = nil
    }
}
