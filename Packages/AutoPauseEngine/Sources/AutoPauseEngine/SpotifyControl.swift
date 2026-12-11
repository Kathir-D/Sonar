import AppKit
import Foundation

/// Spotify player state as reported by AppleScript (`player state`).
public enum SpotifyPlayerState: String, Sendable, Equatable {
    case playing
    case paused
    case stopped
    /// Not running, unreachable, or unrecognized response.
    case unknown
}

/// Test seam + contract boundary for everything the engine needs from Spotify.
///
/// Implementations must:
/// - match only `bundleID == com.spotify.client` (never Dock/window),
/// - use explicit `play`/`pause` (never the `playpause` toggle),
/// - run AppleScript off the main thread with `with timeout of 4 seconds`.
public protocol SpotifyControl: Sendable {
    static var spotifyBundleID: String { get }
    /// Current player state (nil only on transport failure, not on stopped).
    func playerState() -> SpotifyPlayerState?
    /// Current `sound volume` 0...100, nil when unreadable.
    func volume() -> Int?
    /// Set `sound volume`, clamped to 0...100.
    func setVolume(_ value: Int)
    func play()
    func pause()
    /// pid of the running Spotify app, nil when not running.
    func spotifyPID() -> pid_t?

    /// Player state and volume in one go.
    ///
    /// A protocol *requirement*, not just an extension convenience, and that
    /// distinction is the whole point. Members of a protocol extension are
    /// statically dispatched through an existential, so with this living in the
    /// extension every `control.stateAndVolume()` in the adapter ran the
    /// two-read default and the AppleScript implementation's one-round-trip
    /// version was unreachable - two AppleEvents per duck and per resume
    /// instead of one, which is hundreds of milliseconds on the path the
    /// "instant" mode is named after. The default stays here for fakes.
    func stateAndVolume() -> (state: SpotifyPlayerState?, volume: Int?)
}

public extension SpotifyControl {
    static var spotifyBundleID: String { "com.spotify.client" }

    func stateAndVolume() -> (state: SpotifyPlayerState?, volume: Int?) {
        (playerState(), volume())
    }
}

/// AppleScript strings. `with timeout of 4 seconds` on every command so a
/// hung Spotify can never wedge the engine's serial queue for long.
public enum SpotifyScript {
    public static func wrap(_ body: String) -> String {
        "with timeout of 4 seconds\n\(body)\nend timeout"
    }

    public static var playerState: String {
        wrap("""
        tell application "Spotify"
            if it is running then
                return player state as string
            else
                return "stopped"
            end if
        end tell
        """)
    }

    public static var stateAndVolume: String {
        wrap("""
        tell application "Spotify"
            if it is running then
                return (player state as string) & "/" & ((sound volume as integer) as string)
            else
                return "stopped/0"
            end if
        end tell
        """)
    }

    public static var getVolume: String {
        wrap("""
        tell application "Spotify"
            if it is running then
                return sound volume as integer
            end if
        end tell
        """)
    }

    public static func setVolume(_ value: Int) -> String {
        wrap("tell application \"Spotify\" to set sound volume to \(min(100, max(0, value)))")
    }

    public static var play: String {
        wrap("tell application \"Spotify\" to play")
    }

    public static var pause: String {
        wrap("tell application \"Spotify\" to pause")
    }

    public static func parseState(_ raw: String?) -> SpotifyPlayerState {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "playing": return .playing
        case "paused": return .paused
        case "stopped": return .stopped
        default: return .unknown
        }
    }
}

/// Default `SpotifyControl`: NSAppleScript over the serial caller queue plus
/// NSRunningApplication pid lookup by bundle ID.
public final class AppleScriptSpotifyControl: SpotifyControl, @unchecked Sendable {
    public init() {}

    public func playerState() -> SpotifyPlayerState? {
        guard let raw = run(SpotifyScript.playerState) else { return nil }
        return SpotifyScript.parseState(raw)
    }

    public func stateAndVolume() -> (state: SpotifyPlayerState?, volume: Int?) {
        guard let raw = run(SpotifyScript.stateAndVolume) else { return (nil, nil) }
        let parts = raw.split(separator: "/", maxSplits: 1).map(String.init)
        guard let state = parts.first else { return (nil, nil) }
        let volume = parts.count > 1 ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        return (SpotifyScript.parseState(state), volume)
    }

    public func volume() -> Int? {
        guard let raw = run(SpotifyScript.getVolume)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return Int(raw)
    }

    public func setVolume(_ value: Int) {
        _ = run(SpotifyScript.setVolume(value))
    }

    public func play() {
        _ = run(SpotifyScript.play)
    }

    public func pause() {
        _ = run(SpotifyScript.pause)
    }

    public func spotifyPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyBundleID).first?.processIdentifier
    }

    /// Run one script and return its string result, or nil if it failed.
    ///
    /// `executeAndReturnError` hands back the *error* descriptor when a command
    /// fails, and `.stringValue` on that is the error message: a non-nil string.
    /// Nothing downstream can cope with that. `stateAndVolume` splits the reply
    /// on "/", so an Automation failure ("execution error: Spotify got an
    /// error: Application isn't running (-600)") yields a bogus state and a
    /// bogus volume, and a bogus volume is exactly what the "did the user move
    /// the slider" comparison reads. A revoked Automation grant must read as
    /// "cannot talk to Spotify", not as a half-parsed error string.
    private func run(_ source: String) -> String? {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&error)
        guard error == nil else {
            SpotifyAutomationEvidence.recordFailure(code: (error?[NSAppleScript.errorNumber] as? Int) ?? 0)
            return nil
        }
        SpotifyAutomationEvidence.recordSuccess()
        return result.stringValue
    }
}

/// What actually happened the last time Sonar sent Spotify an Apple Event.
///
/// The Automation grant cannot always be *read*: on some machines
/// `AEDeterminePermissionToAutomateTarget` for Spotify never returns (see
/// `SonarPermissions.probeAutomation`), and the pane then had to guess
/// "blocked" - which also made the Auto-Pause switch refuse to turn on, while
/// the engine was pausing and resuming Spotify perfectly well. A command that
/// went through is proof of the grant; error -1743 is proof of its absence.
public enum SpotifyAutomationEvidence {
    public enum Verdict: Sendable, Equatable {
        case granted
        case denied
        /// -1744: never asked; the system can still show its prompt.
        case needsConsent
        case unknown
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastSuccessAt: Date?
    nonisolated(unsafe) private static var lastDenialAt: Date?
    nonisolated(unsafe) private static var lastDenialCode = 0

    /// Forget all evidence. For tests, which share this process-wide state.
    public static func reset() {
        lock.lock()
        lastSuccessAt = nil
        lastDenialAt = nil
        lastDenialCode = 0
        lock.unlock()
    }

    public static func recordSuccess(at now: Date = Date()) {
        lock.lock()
        lastSuccessAt = now
        lock.unlock()
    }

    /// errAEEventNotPermitted (-1743, refused) or
    /// errAEEventWouldRequireUserConsent (-1744, never asked). Anything else
    /// (timeouts, Spotify not running) says nothing about the grant.
    public static func recordFailure(code: Int, at now: Date = Date()) {
        guard code == -1743 || code == -1744 else { return }
        lock.lock()
        lastDenialAt = now
        lastDenialCode = code
        lock.unlock()
    }

    /// Record what `AEDeterminePermissionToAutomateTarget` answered.
    ///
    /// A definite -1743 (refused) or -1744 (never asked) is newer than any
    /// past success, so it must win: otherwise the pane keeps saying
    /// "granted" after the user revokes the grant in System Settings, until
    /// the next real command fails. Every other answer (granted, Spotify not
    /// running, timeouts) is ignored, and a check that hangs never returns,
    /// so neither can override real success evidence.
    ///
    /// A -1743 that contradicts a past success is confirmed with one real,
    /// read-only Apple Event before it is believed, so a check that answers
    /// for the wrong identity cannot beat commands that still reach Spotify.
    /// A revoked grant fails that event with -1743 at once and shows no
    /// prompt, and the denial it records ends further confirmations. If the
    /// check keeps contradicting real events, every read confirms again. A
    /// confirmation that cannot answer (a hung Spotify can take the script's
    /// full 4 s, past the 3 s read deadline) records nothing, so the past
    /// success stands; the overrun only sets off the app's usual timed-out
    /// read handling. -1744 is never confirmed this way: a real send would
    /// raise the consent prompt. The confirmation blocks, so call this off
    /// the main thread.
    public static func recordProbe(
        status: Int32,
        at now: Date = Date(),
        confirm: () -> Void = { _ = AppleScriptSpotifyControl().playerState() }
    ) {
        if status == -1743, verdict == .granted {
            confirm()
            return
        }
        recordFailure(code: Int(status), at: now)
    }

    /// The most recent evidence wins.
    public static var verdict: Verdict {
        lock.lock()
        defer { lock.unlock() }
        guard let denied = lastDenialAt else { return lastSuccessAt == nil ? .unknown : .granted }
        if let ok = lastSuccessAt, ok > denied { return .granted }
        return lastDenialCode == -1744 ? .needsConsent : .denied
    }

    /// Send one harmless read to Spotify now, to gather evidence. Blocks for
    /// at most the script's own 4 s timeout; call off the main thread.
    @discardableResult
    public static func probe() -> Verdict {
        _ = AppleScriptSpotifyControl().playerState()
        return verdict
    }
}
