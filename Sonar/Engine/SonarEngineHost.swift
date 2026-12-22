import AutoPauseEngine
import Combine
import Foundation

/// UI-facing engine state for the menu dot + diagnostics.
enum AutoPauseUIState: String {
    case idle
    case listening
    case ducked
    case tapUnavailable
}

/// A weak, Sendable reference to the host, for handing `onEvent` back to the
/// main thread.
private final class WeakHost: @unchecked Sendable {
    weak var value: SonarEngineHost?
    init(_ value: SonarEngineHost) { self.value = value }
}

/// App singleton owning the `AutoPauseController`. Applies prefs live;
/// the tap itself rebuilds only when its rules change (see TapDetector).
final class SonarEngineHost: ObservableObject {
    static let shared = SonarEngineHost()

    let controller = AutoPauseController()

    @Published private(set) var uiState: AutoPauseUIState = .idle
    @Published private(set) var tapStatusText = "Tap idle"
    @Published private(set) var tapRMS: Float = 0
    /// Loudest block from other apps over the last ~1.5 s, for the pane's level
    /// readout next to the sensitivity slider.
    @Published private(set) var otherAppsLevel: Float = 0
    @Published private(set) var lastEventText = "—"
    /// Nil while poll has no current result, which is normal while the tap
    /// decides: the engine does not scan then.
    @Published private(set) var pollActive: Bool?
    @Published private(set) var loudCountdown: TimeInterval?
    @Published private(set) var quietCountdown: TimeInterval?
    /// Which detector the engine is actually using. `.poll` means Sonar cannot
    /// tell silence from sound, so a paused video can hold the resume for
    /// seconds — the UI has to say that out loud rather than looking healthy.
    @Published private(set) var drivingDetector: DetectorKind = .poll

    /// True only when the tap is genuinely capturing audio. Not "the tap
    /// object exists" and not "the status says active": a mis-built aggregate
    /// comes up clean and then delivers nothing, and treating that as working
    /// is what made this feature look enabled while it did nothing.
    var tapIsOperational: Bool {
        guard let tap = controller.tap else { return false }
        // Buffers without the System Audio Recording grant are all silence.
        guard tap.captureIsAuthorized else { return false }
        return tap.isCapturing && {
            if case .active = tap.status { return true }
            return false
        }()
    }

    private var lastRulesFingerprint = ""
    /// Ends `runTapForPermission()`. Nil when no such run is active.
    private var permissionTapTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    init() {
        // The engine calls this on its own queue, and `handle` mutates
        // @Published state, so the hop to main is required. Going through a
        // weak box keeps the `@Sendable` closure holding only Sendable things:
        // capturing `self` directly would either retain the host for as long as
        // the engine lives, or - with `[weak self]` - capture an optional
        // `var` that Swift 6 will not let a concurrent closure touch.
        let host = WeakHost(self)
        controller.onEvent = { event in
            DispatchQueue.main.async { host.value?.handle(event) }
        }
        // One-off build facts (the stream format the HAL settled on, an
        // aggregate that never came alive) belong in the log next to the
        // duck/restore timeline, not just in a transient status string.
        controller.tap?.onDiagnostic = { message in
            SonarLog.write("tap: \(message)")
        }
        controller.adapter.onDiagnostic = { message in
            SonarLog.write("spotify: \(message)")
        }
        controller.onDiagnostic = { message in
            SonarLog.write("engine: \(message)")
        }
        // Companion tools (trak) read the duck phase from state.json. Purely
        // an observer: the engine never learns whether anyone is listening.
        controller.adapter.onPhaseChange = { phase, pid in
            SonarStatePublisher.shared.publish(phase, pid: pid)
        }
    }

    /// Start the engine with the current prefs (called once at launch).
    func start(with prefs: AutoPausePreferencesModel) {
        // A fade is 20 AppleScript writes with sleeps; run it on the adapter's
        // queue so the engine's 10 Hz loop keeps evaluating streaks throughout.
        controller.adapterDispatch = .onAdapterQueue
        lastRulesFingerprint = prefs.rulesFingerprint
        apply(prefs, forceTapRebuild: true)
        controller.start()
        SonarLog.write("engine started")
    }

    /// Live-apply prefs. Restarts the tap only when rules changed.
    func apply(_ prefs: AutoPausePreferencesModel, forceTapRebuild: Bool = false) {
        let wasEnabled = controller.enabled
        controller.enabled = prefs.enabled
        controller.fusion.activeDuration = prefs.activeDuration
        controller.fusion.quietDuration = prefs.quietDuration
        controller.adapter.mode = prefs.mode
        controller.adapter.fadeOutDuration = prefs.fadeOutDuration
        controller.adapter.fadeInDuration = prefs.fadeInDuration
        controller.poll.filter = prefs.sourceFilter

        let fingerprint = prefs.rulesFingerprint
        var tapConfig = controller.tap?.config ?? TapConfig()
        tapConfig.threshold = Float(prefs.threshold)
        tapConfig.filter = prefs.sourceFilter
        // The tap reports "is it loud right now"; fusion owns how long it has
        // to stay that way. Leaving the tap's own dwell at its 1 s default
        // meant the two stacked and the "Instant" preset still took over a
        // second to react, because the tap never reported itself active in
        // time for the 0.1 s fusion streak to matter.
        tapConfig.activeDuration = 0
        // How long a gap inside the other app's sound is bridged. 0.15 s (the
        // old fixed value) is shorter than the pause between two words, so
        // ordinary dialogue restarted the trigger countdown at nearly every
        // word and never paused anything. The bridge no longer delays the
        // resume either: fusion counts the resume delay from the last sound
        // actually heard (`AudioSignal.lastLoudAt`).
        tapConfig.gapTolerance = prefs.gapBridge
        if forceTapRebuild || fingerprint != lastRulesFingerprint {
            lastRulesFingerprint = fingerprint
            if controller.tap?.isRunning == true {
                controller.tap?.stop()
                controller.tap?.config = tapConfig
                controller.tap?.start()
                SonarLog.write("tap restarted (rules changed)")
            } else {
                // Not running yet: hand the rules over and let `start()` build.
                // Starting here raced the engine's own start-up sweep, which
                // destroyed the aggregate this had just created - the tap came
                // up "active" and then delivered nothing at all.
                controller.tap?.config = tapConfig
            }
        } else {
            controller.tap?.config = tapConfig
        }

        // On switch-off, always queue a restore rather than only when already
        // ducked: a duck the last tick dispatched may not have taken ownership
        // yet, and with no ticks left nothing else would undo its pause. The
        // restore is queued behind any in-flight tick, so it runs after that
        // tick's duck on the adapter's serial queue, and is a no-op when
        // nothing was paused.
        if !prefs.enabled, wasEnabled || controller.adapter.isOwned {
            controller.restoreAfterSwitchOff()
        }
        SonarStatePublisher.shared.setEnabled(
            prefs.enabled, current: controller.adapter.phase, pid: controller.adapter.ownedPID)
        refreshDiagnostics()
        DispatchQueue.main.async { [weak self] in self?.updateUIState() }
    }

    /// Run the tap while Auto-Pause is off, for "Grant…".
    ///
    /// Creating a tap is what raises the system prompt, and real audio through
    /// it is the only proof of the grant until Sonar is relaunched. Auto-Pause
    /// cannot be switched on without that proof, and its own tap runs only
    /// while it is on. The run has no time limit, because the proof needs a
    /// sound from another app. It ends on proof, on a refusal, or when
    /// Auto-Pause is switched on and takes the tap over.
    func runTapForPermission() {
        guard !controller.enabled, let tap = controller.tap else { return }
        permissionTapTimer?.invalidate()
        tap.stop()
        tap.start()
        // The pane can be closed and the engine sends no events while off.
        permissionTapTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateUIState()
        }
        SonarLog.write("tap started to ask for the system audio permission")
    }

    private func endPermissionTap() {
        guard let timer = permissionTapTimer else { return }
        timer.invalidate()
        permissionTapTimer = nil
        guard !controller.enabled else { return }
        controller.tap?.stop()
        SonarLog.write("tap released (Auto-Pause is off)")
    }

    /// Publish a diagnostics snapshot (called by the pane timer + apply).
    func refreshDiagnostics() {
        let poll = controller.poll.latestSignal
        let tap = controller.tap?.latestSignal
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pollActive = poll?.isActive
            self.tapRMS = tap?.rms ?? self.controller.tap?.lastRMS ?? 0
            self.otherAppsLevel = self.tapIsOperational ? (self.controller.tap?.recentLevel ?? 0) : 0
            let now = Date()
            if let start = self.controller.fusion.loudStreakStart {
                let elapsed = now.timeIntervalSince(start)
                self.loudCountdown = max(0, self.controller.fusion.activeDuration - elapsed)
                self.quietCountdown = nil
            } else if let start = self.controller.fusion.quietStreakStart {
                let elapsed = now.timeIntervalSince(start)
                self.quietCountdown = max(0, self.controller.fusion.quietDuration - elapsed)
                self.loudCountdown = nil
            } else {
                self.loudCountdown = nil
                self.quietCountdown = nil
            }
            self.updateUIState()
        }
    }

    // MARK: - Internals

    private func handle(_ event: EngineEvent) {
        switch event {
        case .candidate(let source):
            lastEventText = "Candidate (\(source))"
            SonarLog.write("candidate: \(source)")
        case .ducked(let source):
            lastEventText = "Ducked (\(source))"
            SonarLog.write("ducked: \(source)")
        case .restored:
            lastEventText = "Restored"
            SonarLog.write("restored")
        case .relinquished(let reason):
            lastEventText = "Relinquished (\(reason.rawValue))"
            SonarLog.write("relinquished: \(reason.rawValue)")
        case .skippedNotPlaying:
            lastEventText = "Skipped (Spotify not playing)"
        case .tapReady:
            lastEventText = "Tap starting (waiting for buffers)"
            SonarLog.write("tap ready: waiting for buffers to confirm it carries audio")
        case .tapVerified:
            lastEventText = "Tap capturing (loudness detection)"
            SonarLog.write("tap verified: RMS detection is driving decisions (silence is now measured)")
        case .tapUnavailable(let reason):
            lastEventText = "Tap unavailable — poll-only"
            tapStatusText = "Tap unavailable (poll-only)"
            SonarLog.write("tap unavailable: \(reason)")
        }
        updateUIState()
    }

    private func updateUIState() {
        drivingDetector = controller.drivingDetector
        // Buffers arriving is the only proof that capture is permitted, so it
        // is what the permissions pane goes by - see SonarPermissions.
        let authorization = controller.tap?.captureAuthorization
        let grantProven = authorization == .granted
        SonarPermissions.shared.noteTapIsCapturing(tapIsOperational, grantProven: grantProven)
        if grantProven || authorization == .denied || controller.enabled { endPermissionTap() }
        if controller.adapter.isOwned {
            uiState = .ducked
            return
        }
        guard let tap = controller.tap else {
            tapStatusText = "Tap off (poll-only)"
            uiState = pollActive == true ? .listening : .idle
            return
        }
        switch tap.status {
        case .active:
            if tap.isCapturing {
                tapStatusText = String(format: "Tap capturing (RMS %.3f)", tap.lastRMS)
                uiState = .listening
            } else {
                // Started but starved: the buffers that prove it works have not
                // arrived. Reporting "active" here is what made this look
                // enabled while it measured nothing.
                tapStatusText = "Tap started, no audio (poll-only)"
                uiState = .tapUnavailable
            }
        case .starting:
            tapStatusText = "Tap starting…"
            uiState = .listening
        case .unavailable(let reason):
            tapStatusText = "Tap unavailable (poll-only): \(reason)"
            uiState = .tapUnavailable
        case .idle:
            tapStatusText = "Tap idle"
            uiState = pollActive == true ? .listening : .idle
        }
    }
}
