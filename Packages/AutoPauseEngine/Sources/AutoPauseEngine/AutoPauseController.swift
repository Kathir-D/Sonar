import AppKit
import Foundation

/// Which detector is actually driving decisions right now.
///
/// This is not a preference, it is a fact about what the machine can tell us:
/// only the tap measures loudness. Poll can answer "is this process holding the
/// audio output", never "is it making sound", so a paused video in a browser
/// reads as loud and the resume is seconds late.
public enum DetectorKind: String, Sendable {
    case tap
    case poll
}

/// Where the Spotify adapter's work runs relative to the engine's tick.
public enum AdapterDispatch: Sendable, Equatable {
    /// The tick calls the adapter's synchronous variants, so a test can tick and
    /// immediately assert ownership. Deterministic, at the cost of the tick
    /// waiting on AppleEvents.
    case onEngineQueue
    /// The tick hands work to the adapter's own serial queue and moves on.
    ///
    /// This is what production uses, and the reason is a fade: `fade()` is a
    /// loop of AppleScript volume writes with a sleep between each, so a
    /// nominal 2 s fade occupied the engine queue for two whole seconds during
    /// which no loud/quiet streak could be evaluated at all - the resume could
    /// not even be *noticed*, let alone acted on. Every command still runs on
    /// one queue, so `NSAppleScript` is never entered from two threads at once.
    case onAdapterQueue
}

/// Engine-level diagnostics for the prefs pane and log.
public enum EngineEvent: Sendable, Equatable {
    case candidate(source: String)
    case ducked(source: String)
    case restored
    case relinquished(RelinquishReason)
    case skippedNotPlaying
    case tapUnavailable(reason: String)
    /// The tap started: loudness (RMS) detection is live, so silence is
    /// finally distinguishable from sound.
    case tapReady
    /// The tap has carried real signal, so it is now trusted over poll.
    case tapVerified
}

/// Orchestrates poll + tap detectors, fusion, and the fade adapter.
///
/// - Ticks every `tickInterval` (0.1 s): tap latest (or a poll refresh when
///   the tap is not live), fusion evaluate, duck/restore/reconcile.
/// - Also ticks when the tap turns loud or quiet, and once when the streak
///   that starts there reaches its delay, so neither waits for the timer.
/// - Runs the tap only while `enabled` is true. A running tap costs CPU, and the
///   app that owns it is listed as recording system audio.
/// - Owns nothing Spotify-side itself; all playback goes through
///   `SpotifyFadeAdapter` (ownership, generations, serial queue).
/// - If the tap reports `.unavailable`/`.denied`, the engine keeps running
///   poll-only and emits `.tapUnavailable` for the diagnostics banner.
public final class AutoPauseController: @unchecked Sendable {
    public var poll: any RefreshingDetector
    /// Nil (or unavailable) means poll-only mode.
    public var tap: TapDetector?
    public var fusion = FusionState()
    public var adapter: SpotifyFadeAdapter
    /// Set on main by the app, read by the tick on the engine queue, so it is
    /// behind a lock.
    public var enabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _enabled
        }
        set {
            // The tap runs only while Auto-Pause is on. It starts before a tick
            // can see "on", so that tick holds for the build and poll does not
            // decide.
            if started, newValue != enabled { setTapRunning(newValue) }
            stateLock.lock()
            let oldValue = _enabled
            _enabled = newValue
            stateLock.unlock()
            // Streaks measured before Auto-Pause was switched off describe a
            // room nobody was listening to. Without this, a loud streak that
            // began before the switch-off was still "running" when it came
            // back on, and the first tick paused at once.
            guard newValue != oldValue else { return }
            queue.async { [weak self] in
                self?.forgetEpisode()
                // Same for the last scan: no tick replaces it while switched off.
                self?.poll.suspend()
                // No tick updates this while off, and the tap is released.
                if !newValue { self?.drivingDetector = .poll }
            }
        }
    }

    /// Drop everything that belongs to the running loud or quiet episode.
    /// Engine queue only.
    private func forgetEpisode() {
        fusion.reset()
        candidateAnnounced = false
        // A takeover belongs to the episode it happened in. With no ticks,
        // nothing reaches `.quiet` to clear it.
        suppressDuckUntilQuiet = false
    }

    /// True between `start()` and `stop()`. Set on the caller's thread (main).
    private var started = false
    /// Internal, not private, so tests can check the calls without building a
    /// real tap.
    lazy var setTapRunning: (Bool) -> Void = { [weak self] run in
        if run { self?.tap?.start() } else { self?.tap?.stop() }
    }
    /// Guards `_enabled` and `_drivingDetector`.
    private let stateLock = NSLock()
    private var _enabled = true
    public var tickInterval: TimeInterval = 0.1
    /// Where adapter work runs. Tests use `.onEngineQueue`; the app sets
    /// `.onAdapterQueue` so a fade cannot stall detection.
    public var adapterDispatch: AdapterDispatch = .onEngineQueue
    /// Minimum spacing between ownership reconciliations.
    ///
    /// Reconcile costs an AppleEvent round trip (or several), and it used to
    /// run on every 0.1 s tick. That starved the fusion evaluation: measured
    /// with quietDuration = 1 s, resume actually took ~5.3 s because the tick
    /// was still draining queued AppleEvents. Detecting a manual pause/resume
    /// or volume nudge does not need 10 Hz.
    public var reconcileInterval: TimeInterval = 0.5

    /// Called on an arbitrary queue for diagnostics / logging.
    public var onEvent: (@Sendable (EngineEvent) -> Void)?

    /// Low-rate engine telemetry. The decisions are only as good as the loop
    /// that makes them, so the loop itself has to be observable: a tick rate
    /// that has quietly collapsed is indistinguishable from "detection is
    /// slow" from the outside.
    public var onDiagnostic: (@Sendable (String) -> Void)?

    /// Internal, not private, so tests can run a tick on it and drain it.
    let queue = DispatchQueue(label: "sonar.autopause-engine")
    private var timer: DispatchSourceTimer?
    /// One-shot tick at the end of the running streak. Engine-queue confined,
    /// as are the two properties below.
    private var deadlineTimer: DispatchSourceTimer?
    private var deadline: Date?
    /// False until `start()` and after `stop()`: the tap must not tick then.
    private var promptTicksEnabled = false
    private var tapIsUsable = true
    private var lastReconcileAt: Date?
    /// Set once the tap's IOProc has delivered a buffer since it was built.
    ///
    /// An aggregate containing only a tap can come up cleanly, report "active",
    /// and then deliver nothing at all (that is exactly what a mis-built
    /// aggregate does: zero streams, no callbacks, no error). Trusting a tap in
    /// that state means loudness detection silently never fires, which is worse
    /// than the poll fallback, so the tap only earns the vote by proving it
    /// carries buffers. Poll drives decisions until then and is the permanent
    /// fallback when the tap is unavailable.
    ///
    /// Cleared by `.starting`, which is now published on *every* rebuild and not
    /// only on the first one. It used to survive a rebuild, on the grounds that
    /// `.tapVerified` re-announcing itself every time the tap rebuilt was one log
    /// line per rebuild — but a verification that is never re-established is not
    /// a verification, it is a launch-time memory: a tap that measured real
    /// loudness, then went silent when the output device changed underneath it,
    /// kept its clean bill of health and kept every decision for the rest of the
    /// session. One line per rebuild is the right price for that being visible.
    private var tapHasAudibleSignal = false
    /// Observation from `NSApplication.willTerminateNotification`, so quitting
    /// while ducked does not leave Spotify paused with nothing scheduled to
    /// resume it. The observer captures the controller weakly, so this token is
    /// only a removal handle.
    private var terminateObserver: NSObjectProtocol?
    private var _drivingDetector: DetectorKind = .poll
    /// Whether the last tick found the tap refused by TCC, so the change is
    /// announced once rather than on every tick.
    private var announcedCaptureRefused = false
    /// Fusion reports `.candidate` on every tick once the streak is long
    /// enough. Emit the event only on the transition into that state so the
    /// diagnostics log shows one line per episode, not one per tick.
    private var candidateAnnounced = false
    /// Set when ownership is relinquished because the user manually resumed or
    /// changed volume while another app was loud. Suppresses re-ducking for the
    /// remainder of the current loud episode so Sonar does not fight the user;
    /// cleared once the room goes `.quiet` (or the engine stops).
    private let suppressionLock = NSLock()
    private var _suppressDuckUntilQuiet = false
    private var suppressDuckUntilQuiet: Bool {
        get {
            suppressionLock.lock()
            defer { suppressionLock.unlock() }
            return _suppressDuckUntilQuiet
        }
        set {
            suppressionLock.lock()
            _suppressDuckUntilQuiet = newValue
            suppressionLock.unlock()
        }
    }
    /// Tick-rate telemetry state (engine-queue confined).
    private var tickCounter = 0
    private var lastTickReport = Date()
    /// Often enough to diagnose a collapsed loop, rare enough that a day of
    /// running does not push the bounded log's useful history out.
    private static let tickReportInterval: TimeInterval = 30

    /// Which detector the last tick actually used. `.tap` only while the tap
    /// is receiving buffers; otherwise poll-only, which the UI must say out
    /// loud because it cannot tell silence from sound.
    public private(set) var drivingDetector: DetectorKind {
        get { stateLock.withLock { _drivingDetector } }
        set { stateLock.withLock { _drivingDetector = newValue } }
    }

    public init(
        poll: any RefreshingDetector = PollDetector(),
        tap: TapDetector? = TapDetector(),
        adapter: SpotifyFadeAdapter = SpotifyFadeAdapter()
    ) {
        self.poll = poll
        self.tap = tap
        self.adapter = adapter
        adapter.onEvent = { [weak self] event in self?.forward(event) }
        tap?.onStatusChange = { [weak self] status in self?.tapStatusChanged(status) }
        tap?.onActivityChange = { [weak self] in
            self?.queue.async {
                guard let self, self.promptTicksEnabled else { return }
                self.tick()
            }
        }
    }

    /// Internal, not private, so tests can turn it on without `start()`.
    func setPromptTicks(_ on: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.promptTicksEnabled = on
            if !on {
                self.deadlineTimer?.cancel()
                self.deadlineTimer = nil
                self.deadline = nil
            }
        }
    }

    /// Tick once when the running streak reaches its delay. Called on every
    /// tick; does nothing while that moment is unchanged.
    private func scheduleDeadlineTick() {
        guard promptTicksEnabled, let next = fusion.nextDeadline(), next != deadline else { return }
        deadline = next
        deadlineTimer?.cancel()
        // Strict: the default leeway is 10% of the delay.
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(
            deadline: .now() + max(0.001, next.timeIntervalSinceNow), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self, self.promptTicksEnabled else { return }
            self.deadline = nil
            self.tick()
        }
        t.resume()
        deadlineTimer = t
    }

    public func start() {
        // Clean up aggregate devices left by a previous run before making a
        // new one, so a force quit cannot pile them up in Audio MIDI Setup.
        let swept = TapDetector.purgeStaleAggregates()
        if !swept.isEmpty {
            onDiagnostic?(
                "removed \(swept.count) leftover aggregate(s): "
                    + swept.map { "\($0.id) (\($0.status))" }.joined(separator: ", ")
            )
        }
        poll.start()
        setPromptTicks(true)
        started = true
        if enabled { setTapRunning(true) }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + tickInterval, repeating: tickInterval)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        observeTermination()
    }

    /// Quitting Sonar is indistinguishable, from Spotify's point of view, from
    /// deciding to leave the music paused: the process that knows it was ducked
    /// is going away, and the tick loop stops. So a normal quit (Cmd-Q, logout)
    /// hands the music back on the way out. A force quit cannot be helped -
    /// no code runs at all - which is the one case in this feature where a
    /// wrong music state is unavoidable, and the reason this hook exists for
    /// every other exit path.
    private func observeTermination() {
        guard terminateObserver == nil else { return }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.adapter.restoreAtShutdown()
        }
    }

    public func stop() {
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
            terminateObserver = nil
        }
        timer?.cancel()
        timer = nil
        setPromptTicks(false)
        poll.stop()
        started = false
        setTapRunning(false)
        // On the queue: a tick or a switch-off can still be running there.
        queue.sync {
            forgetEpisode()
            lastReconcileAt = nil
            tapHasAudibleSignal = false
        }
    }

    /// Hand back anything Auto-Pause paused, for a switch-off.
    ///
    /// Runs on the engine queue, so it waits for a tick already in flight.
    /// That tick can have passed its `enabled` checks before the switch-off
    /// (or, off-then-on fast, see `enabled` true again) and dispatched a duck.
    /// Queued from the caller's thread, the restore could land before that
    /// duck on the adapter queue; the duck then superseded it, and no tick was
    /// left to undo the pause. Queued from here, it always comes after.
    public func restoreAfterSwitchOff() {
        queue.async { [weak self] in
            guard let self else { return }
            switch self.adapterDispatch {
            case .onEngineQueue: self.adapter.restoreSync()
            case .onAdapterQueue: self.adapter.restore()
            }
        }
    }

    /// Test hook: the takeover suppression flag.
    var isSuppressingDuckForTesting: Bool { suppressDuckUntilQuiet }

    /// Test hook: returns after all work queued on the engine queue has run.
    func drainEngineQueueForTesting() {
        queue.sync {}
    }

    /// Test hook: returns when the engine queue and the adapter queue are
    /// both idle. Engine work goes first, because it can queue adapter work;
    /// adapter work never queues engine work.
    func waitUntilIdleForTesting() {
        queue.sync {}
        adapter.waitUntilIdleForTesting()
    }

    /// One engine tick. Public + synchronous for tests.
    public func tick() {
        // The engine queue is a GCD worker thread, and the poll scan plus the
        // AppleEvent reads hand back autoreleased objects (NSAppleScript
        // descriptors, NSRunningApplication results). Without a pool they get
        // over-released and the next tick reads freed memory.
        autoreleasepool {
            guard enabled else { return }
            // Poll can only ask "does this process hold the audio output?", never "is
            // it making sound" - 45s of pure digital silence reads as loud,
            // and an app holding the device (a paused browser tab) reads as
            // loud for as long as it holds it. Measured on macOS 27: a browser
            // playing a video reports "not running output" while the tap
            // clearly sees the sound. So while the tap is live it is the only
            // signal that gets a vote, and poll is the fallback rather than a
            // second opinion to overrule it.
            // `isCapturing`, not "the tap exists": a tap that never delivers
            // buffers measures nothing, and trusting it would mean never
            // pausing at all.
            //
            // And not without the System Audio Recording grant either: a tap
            // without it delivers buffers on time, every one of them silent,
            // so it passes every liveness check and then reports the room as
            // permanently quiet. That is the state every ad-hoc-signed update
            // leaves Sonar in until the grant is given again, and it looked
            // exactly like "Auto-Pause stopped working".
            let capturePending = tap?.captureAuthorizationPending ?? false
            let captureRefused = !(tap?.captureIsAuthorized ?? true) && !capturePending
            if captureRefused != announcedCaptureRefused {
                announcedCaptureRefused = captureRefused
                if captureRefused {
                    onEvent?(.tapUnavailable(
                        reason: "System Audio Recording is not allowed for Sonar "
                            + "(\(tap?.captureAuthorization.rawValue ?? "unknown"))"))
                }
            }
            // Not during a build either: its first buffers arrive before it ends,
            // while the signal is still the one from before the build.
            let tapIsBuilding = tap?.isRebuilding ?? false
            let tapIsLive = !tapIsBuilding && tapIsUsable && (tap?.captureIsAuthorized ?? true) && (tap?.isCapturing ?? false)
            // A tap that is mid-rebuild is not the same as a tap that is
            // unavailable, and `isCapturing` cannot tell them apart: it is false
            // for the whole second or two a build takes. Letting poll decide
            // through that window was the worst of both detectors - the engine
            // switched sources mid-episode and credited the streak to poll,
            // which reads a browser holding the output as loud, so plugging in
            // AirPods (a rebuild) paused the music while the room was silent.
            // Holding is the only honest answer: there is no evidence either
            // way, so no new episode starts, and a resume waits its full delay
            // again after the build. When the
            // build lands, the tap either captures (and takes the vote back) or
            // reports `.unavailable` (and `tapIsUsable` hands it to poll for
            // good).
            //
            // Same for a grant that is still being decided: the answer is
            // seconds away, and the alternative is poll pausing the music for
            // every app that holds its output open.
            let tapIsRebuilding = !tapIsLive && (tapIsBuilding || capturePending)
            // Each scan makes coreaudiod work much harder than the tap does, so
            // do not scan for a result that gets no vote. `suspend()` also drops
            // the last result: after a fallback, poll decides only from a scan
            // that started after the tap stopped being live.
            let pollSignal: AudioSignal?
            if tapIsLive || tapIsRebuilding {
                poll.suspend()
                pollSignal = nil
            } else {
                pollSignal = poll.refresh()
            }
            if tapIsLive, !tapHasAudibleSignal {
                tapHasAudibleSignal = true
                onEvent?(.tapVerified)
            } else if !tapIsLive, !tapIsRebuilding {
                tapHasAudibleSignal = false
            }
            // Reported as `.poll` while a rebuild is in flight even though poll
            // is not being consulted: the honest answer to "Sonar can tell
            // silence from sound right now" is no, and the label is only
            // correct again a second later.
            drivingDetector = tapIsLive ? .tap : .poll
            let decision: FusionDecision
            if tapIsRebuilding {
                // Nothing is measured now, so no streak can run across it.
                fusion.reset()
                decision = .hold
            } else if tapIsLive {
                decision = fusion.evaluate(poll: nil, tap: tap?.latestSignal)
                scheduleDeadlineTick()
            } else if let pollSignal {
                decision = fusion.evaluate(poll: pollSignal, tap: nil)
            } else {
                // No fresh scan yet: no evidence, so no pause and no resume.
                decision = .hold
            }
            // Validate ownership on every tick, not only on `.hold`.
            //
            // Reconcile is the only thing that notices when the world stops
            // matching our assumption - the user pressed play, paused it,
            // moved the volume, quit Spotify, or it restarted. Restricting it
            // to `.hold` meant a long loud streak never re-checked, so an
            // ownership that had gone stale survived indefinitely: the engine
            // believed it had paused Spotify, `duck()` short-circuited on
            // `isOwned`, and auto-pause silently stopped working until the app
            // was restarted. Seen live after toggling Auto-Pause off and on.
            //
            // The throttle is what keeps this affordable: one AppleEvent round
            // trip per `reconcileInterval`, not per tick.
            if adapter.isOwned, shouldReconcile() {
                switch adapterDispatch {
                case .onEngineQueue: adapter.reconcileSync()
                case .onAdapterQueue: adapter.reconcile()
                }
            }

            tickCounter += 1
            let now = Date()
            if now.timeIntervalSince(lastTickReport) > Self.tickReportInterval {
                let elapsed = now.timeIntervalSince(lastTickReport)
                onDiagnostic?(
                    "tick: \(String(format: "%.1f", Double(tickCounter) / elapsed)) Hz "
                        + "detector=\(drivingDetector.rawValue) "
                        + "mode=\(adapter.mode.rawValue) tap=\(String(format: "%.4f", tap?.lastRMS ?? 0)) "
                        + "poll=\(pollSignal.map { $0.isActive ? "loud" : "quiet" } ?? "none") decision=\(decision) "
                        + "active=\(String(format: "%.1f", fusion.activeDuration))s "
                        + "quiet=\(String(format: "%.1f", fusion.quietDuration))s owned=\(adapter.isOwned)"
                )
                lastTickReport = now
                tickCounter = 0
            }
            switch decision {
            case .candidate(let source):
                if suppressDuckUntilQuiet {
                    break
                }
                if !candidateAnnounced {
                    candidateAnnounced = true
                    onEvent?(.candidate(source: source))
                }
                // Re-checked here so a tick already past the guard at the top
                // does not duck needlessly after a switch-off. This guard alone
                // does not close the race (off then on passes it); the
                // switch-off restore is safe because `restoreAfterSwitchOff`
                // queues it behind this tick.
                guard enabled else { return }
                switch adapterDispatch {
                case .onEngineQueue: adapter.duckSync(source: source)
                case .onAdapterQueue:
                    // A reconcile queued earlier in this tick can relinquish
                    // and set the flag after it was read above. Check it again
                    // when the duck actually runs, so that duck does not
                    // override the user's play or volume change.
                    adapter.duck(source: source) { [weak self] in
                        !(self?.suppressDuckUntilQuiet ?? true)
                    }
                }
            case .quiet:
                suppressDuckUntilQuiet = false
                candidateAnnounced = false
                switch adapterDispatch {
                case .onEngineQueue: adapter.restoreSync()
                case .onAdapterQueue: adapter.restore()
                }
            case .hold:
                break
            }
        }
    }

    /// True at most once per `reconcileInterval`. Cheap guards first so the
    /// throttle never costs an AppleEvent of its own.
    private func shouldReconcile() -> Bool {
        guard adapter.isOwned else { return false }
        let now = Date()
        if let last = lastReconcileAt, now.timeIntervalSince(last) < reconcileInterval {
            return false
        }
        lastReconcileAt = now
        return true
    }

    // MARK: - Internals

    private func tapStatusChanged(_ status: TapStatus) {
        switch status {
        case .unavailable(let reason):
            tapIsUsable = false
            tapHasAudibleSignal = false
            onEvent?(.tapUnavailable(reason: reason))
        case .active:
            tapIsUsable = true
            onEvent?(.tapReady)
        case .starting:
            tapIsUsable = true
            // A rebuild is in progress, so the tap that was verified is being
            // replaced: the verdict has to be earned again by whatever comes
            // back, not inherited by it.
            tapHasAudibleSignal = false
        case .idle:
            break
        }
    }

    private func forward(_ event: AdapterEvent) {
        switch event {
        case .ducked(let source): onEvent?(.ducked(source: source))
        case .restored: onEvent?(.restored)
        case .relinquished(let reason):
            if reason == .manuallyResumed || reason == .volumeChangedByUser {
                suppressDuckUntilQuiet = true
            }
            onEvent?(.relinquished(reason))
        case .skippedNotPlaying: onEvent?(.skippedNotPlaying)
        }
    }
}
