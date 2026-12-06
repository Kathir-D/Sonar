import Foundation

/// The "System Audio Recording" grant (`kTCCServiceAudioCapture`), read from TCC.
///
/// Why this exists: a Core Audio process tap created *without* the grant does
/// not fail. It starts, the aggregate comes alive and the IOProc is called at
/// the normal rate - with every sample exactly zero. Measured on macOS 26.5
/// with a 440 Hz tone playing: refused or never-asked grant -> ~94 buffers/s,
/// RMS 0.0000; granted -> RMS 0.26. So "buffers are arriving" is not evidence
/// of permission, and treating it as such let Auto-Pause report itself healthy
/// while it could never pause anything.
///
/// It matters most for Sonar specifically: releases are ad-hoc signed, so every
/// update is a new code identity and the old grant silently stops applying
/// (TCC answers "not determined" again).
///
/// Public API has no reader for this service (`CGPreflightScreenCaptureAccess`
/// is the *screen* capture service and answers differently), so this calls the
/// TCC framework's `TCCAccessPreflight` through `dlsym`. If the symbol is ever
/// missing the answer is `.unknown` and callers fall back to their old
/// behaviour rather than refusing to work.
public enum AudioCapturePermission {
    public enum Status: String, Sendable, Equatable {
        case granted
        case denied
        case notDetermined
        /// The TCC SPI could not be reached. Callers must not treat this as a
        /// refusal.
        case unknown
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?) -> Bool

    private static let serviceName = "kTCCServiceAudioCapture"

    /// Resolved once; function pointers into a system framework are immutable.
    private nonisolated(unsafe) static let symbols: (preflight: Preflight?, request: Request?) = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY)
        else { return (nil, nil) }
        let preflight = dlsym(handle, "TCCAccessPreflight").map { unsafeBitCast($0, to: Preflight.self) }
        let request = dlsym(handle, "TCCAccessRequest").map { unsafeBitCast($0, to: Request.self) }
        return (preflight, request)
    }()

    /// True when TCC can be asked at all on this OS.
    public static var isAvailable: Bool { symbols.preflight != nil }

    /// Current grant. Cheap (one XPC round trip to tccd), safe off the main
    /// thread, never prompts.
    public static func status() -> Status {
        guard let preflight = symbols.preflight else { return .unknown }
        switch preflight(serviceName as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        case 2: return .notDetermined
        default: return .unknown
        }
    }

    /// Ask for the grant. Shows the system prompt only when TCC still would
    /// (never asked); blocks until it is answered, so call it off the main
    /// thread. Returns nil when the SPI is unavailable.
    @discardableResult
    public static func requestAccess() -> Bool? {
        guard let request = symbols.request else { return nil }
        return request(serviceName as CFString, nil)
    }
}
