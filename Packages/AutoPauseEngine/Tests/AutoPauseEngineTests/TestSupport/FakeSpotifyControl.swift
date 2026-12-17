import Foundation
@testable import AutoPauseEngine

/// Scriptable fake: no AppleScript, no Spotify. Records every call.
///
/// The adapter calls it on its own queue while the test reads it, so every
/// property is behind one lock. Hooks are read under the lock and called
/// outside it, because a hook usually calls back into the fake.
final class FakeSpotifyControl: SpotifyControl, @unchecked Sendable {
    private struct State {
        var state: SpotifyPlayerState = .playing
        var transportFails = false
        var currentVolume = 70
        var pid: pid_t? = 1234
        var calls: [String] = []
        var volumesSet: [Int] = []
        var rereadHook: (() -> Void)?
        var volumeSetHook: ((Int) -> Void)?
        var volumeUnreadable = false
    }

    private let lock = NSLock()
    private var s = State()

    private func locked<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&s)
    }

    var state: SpotifyPlayerState {
        get { locked { $0.state } }
        set { locked { $0.state = newValue } }
    }
    var transportFails: Bool {
        get { locked { $0.transportFails } }
        set { locked { $0.transportFails = newValue } }
    }
    var currentVolume: Int {
        get { locked { $0.currentVolume } }
        set { locked { $0.currentVolume = newValue } }
    }
    var pid: pid_t? {
        get { locked { $0.pid } }
        set { locked { $0.pid = newValue } }
    }
    var calls: [String] { locked { $0.calls } }
    var volumesSet: [Int] { locked { $0.volumesSet } }
    /// Fired from inside `playerState`, after the call is recorded.
    var rereadHook: (() -> Void)? {
        get { locked { $0.rereadHook } }
        set { locked { $0.rereadHook = newValue } }
    }
    /// Fired from inside `setVolume`, i.e. from the middle of a fade. This is
    /// the only hook that can land while a fade is in flight, which is what
    /// the generation-token tests need.
    var volumeSetHook: ((Int) -> Void)? {
        get { locked { $0.volumeSetHook } }
        set { locked { $0.volumeSetHook = newValue } }
    }
    /// Models an unreadable `sound volume` (an AppleScript timeout, or a
    /// Spotify that answered with something unparseable). `nil` is not the same
    /// as "the volume is 0", and the adapter has to tell them apart: a nil read
    /// is a transport problem, never a user moving the slider.
    var volumeUnreadable: Bool {
        get { locked { $0.volumeUnreadable } }
        set { locked { $0.volumeUnreadable = newValue } }
    }

    func playerState() -> SpotifyPlayerState? {
        let hook = locked { s -> (() -> Void)? in
            s.calls.append("state")
            return s.rereadHook
        }
        hook?()
        return locked { $0.transportFails ? nil : $0.state }
    }

    func volume() -> Int? {
        locked { s in
            s.calls.append("getVolume")
            return s.volumeUnreadable ? nil : s.currentVolume
        }
    }

    func setVolume(_ value: Int) {
        let v = min(100, max(0, value))
        let hook = locked { s -> ((Int) -> Void)? in
            s.calls.append("setVolume(\(v))")
            s.volumesSet.append(v)
            s.currentVolume = v
            return s.volumeSetHook
        }
        hook?(v)
    }

    func play() {
        locked { s in
            s.calls.append("play")
            s.state = .playing
        }
    }

    func pause() {
        locked { s in
            s.calls.append("pause")
            s.state = .paused
        }
    }

    func spotifyPID() -> pid_t? {
        locked { s in
            s.calls.append("pid")
            return s.pid
        }
    }

    func resetCalls() {
        locked { s in
            s.calls = []
            s.volumesSet = []
        }
    }
}
