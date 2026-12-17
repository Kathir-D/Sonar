import AppKit
import CoreGraphics
import Foundation
import SwiftUI

struct SpotifyHiddenLaunchEnvironment {
    var isSpotifyRunning: () -> Bool
    var isSpotifyHidden: () -> Bool
    var isFinishedLaunching: () -> Bool
    var hideSpotify: () -> Bool
    var hasVisibleWindow: () -> Bool
    var launchBackground: (@escaping (Bool) -> Void) -> Void
    var playWhenReady: () -> Bool
    var runScript: (String) -> String?
    var pollInterval: TimeInterval = 0.05
    var startupTimeout: TimeInterval = 10.0
    var playProbeInterval: TimeInterval = 0.25
    var postPlaySuppressionDuration: TimeInterval = 2.0

    static let spotifyBundleID = "com.spotify.client"

    static var live: SpotifyHiddenLaunchEnvironment {
        SpotifyHiddenLaunchEnvironment(
            isSpotifyRunning: {
                !NSRunningApplication.runningApplications(
                    withBundleIdentifier: spotifyBundleID
                ).isEmpty
            },
            isSpotifyHidden: {
                let apps = NSRunningApplication.runningApplications(
                    withBundleIdentifier: spotifyBundleID
                )
                return !apps.isEmpty && apps.allSatisfy { $0.isHidden }
            },
            isFinishedLaunching: {
                NSRunningApplication.runningApplications(
                    withBundleIdentifier: spotifyBundleID
                ).first?.isFinishedLaunching == true
            },
            hideSpotify: {
                let apps = NSRunningApplication.runningApplications(
                    withBundleIdentifier: spotifyBundleID
                )
                guard !apps.isEmpty else { return false }
                var allHidden = true
                for app in apps {
                    if !app.hide() {
                        allHidden = false
                    }
                }
                return allHidden
            },
            hasVisibleWindow: {
                let pids = Set(
                    NSRunningApplication.runningApplications(
                        withBundleIdentifier: spotifyBundleID
                    ).map(\.processIdentifier)
                )
                guard !pids.isEmpty,
                    let infoList = CGWindowListCopyWindowInfo(
                        [.optionOnScreenOnly, .excludeDesktopElements],
                        kCGNullWindowID
                    ) as? [[String: Any]]
                else {
                    return false
                }
                return infoList.contains { info in
                    guard
                        let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                        pids.contains(ownerPID),
                        let layer = info[kCGWindowLayer as String] as? Int,
                        layer == 0
                    else {
                        return false
                    }
                    return true
                }
            },
            launchBackground: { completion in
                guard
                    let url = NSWorkspace.shared.urlForApplication(
                        withBundleIdentifier: spotifyBundleID
                    )
                else {
                    completion(false)
                    return
                }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.hides = true
                config.addsToRecentItems = false
                NSWorkspace.shared.openApplication(at: url, configuration: config) {
                    app,
                    error in
                    DispatchQueue.main.async {
                        _ = app?.hide()
                        completion(app != nil && error == nil)
                    }
                }
            },
            playWhenReady: {
                let script = """
                    tell application "Spotify"
                        if it is running then
                            if player state is not playing then
                                play
                            end if
                            return player state as string
                        else
                            return "NOT_RUNNING"
                        end if
                    end tell
                    """
                guard let output = runAppleScript(script) else { return false }
                return output.trimmingCharacters(in: .whitespacesAndNewlines)
                    == "playing"
            },
            runScript: { script in
                runAppleScript(script)
            }
        )
    }
}

class SpotifyController: MusicPlayerController {
    // Guards the mutable bookkeeping below. `fetchNowPlayingInfo()` runs on
    // PlaybackModel's polling queue while user actions (play/pause, like,
    // seek) call in from the main thread, so all of this is shared state.
    private let stateLock = NSLock()
    private var lastTrackID: String?
    private var lastTrackType: String?
    private var lastIsLiked: Bool?
    private var longFormInfoCache =
        LRUCache<String, LongFormInfo>(capacity: 100)
    private var pendingLongFormFetches = Set<String>()

    private let preferences: MusicPlayerPreferencesModel
    private let environment: SpotifyHiddenLaunchEnvironment
    private var isHiddenLaunchInFlight = false
    private var pendingLaunchCompletions: [() -> Void] = []

    // MARK: - Shared-state accessors

    private var cachedLastIsLiked: Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastIsLiked
    }

    private func setLastIsLiked(_ value: Bool?) {
        stateLock.lock()
        lastIsLiked = value
        stateLock.unlock()
    }

    private var cachedLastTrackType: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastTrackType
    }

    private func setLastTrackType(_ value: String?) {
        stateLock.lock()
        lastTrackType = value
        stateLock.unlock()
    }

    /// Returns true when this track still needs a like-status lookup.
    private func needsLikedLookup(for trackID: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return trackID != lastTrackID
    }

    private func markLikedLookupDone(for trackID: String) {
        stateLock.lock()
        lastTrackID = trackID
        stateLock.unlock()
    }

    private func beginLongFormFetch(_ cacheKey: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !pendingLongFormFetches.contains(cacheKey) else { return false }
        pendingLongFormFetches.insert(cacheKey)
        return true
    }

    private func endLongFormFetch(_ cacheKey: String) {
        stateLock.lock()
        pendingLongFormFetches.remove(cacheKey)
        stateLock.unlock()
    }

    init(
        preferences: MusicPlayerPreferencesModel,
        environment: SpotifyHiddenLaunchEnvironment = .live
    ) {
        self.preferences = preferences
        self.environment = environment
    }

    func fetchNowPlayingInfo() -> PlaybackInfo? {
        let script = """
                tell application "Spotify"
                    if it is running then
                        set trackName to name of current track
                        set artistName to artist of current track
                        set albumName to album of current track
                        set artworkUrl to artwork url of current track
                        set durationSec to duration of current track
                        set currentSec to player position
                        set isPlayingState to (player state is playing)
                        set trackId to id of current track
                        return trackName & "|||SEP|||" & artistName & "|||SEP|||" & artworkUrl & "|||SEP|||" & durationSec & "|||SEP|||" & currentSec & "|||SEP|||" & isPlayingState & "|||SEP|||" & trackId & "|||SEP|||" & albumName
                    else
                        return "NOT_RUNNING"
                    end if
                end tell
            """

        guard let output = runAppleScript(script), output != "NOT_RUNNING"
        else {
            return nil
        }

        let parts = output.components(separatedBy: "|||SEP|||")
        guard parts.count == 8 else { return nil }

        let title = parts[0]
        let artist = parts[1]
        let imageURL = URL(string: parts[2])
        let totalTime = (Double(parts[3]) ?? 1000) / 1000.0
        let currentTime =
            Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        let isPlaying =
            parts[5].trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        let trackURI = parts[6].trimmingCharacters(in: .whitespacesAndNewlines)
        let album = parts[7]
        let trackComponents = trackURI.components(separatedBy: ":")
        let trackID = trackComponents.last
        let trackType = trackComponents.count > 1 ? trackComponents[1] : nil
        let longFormKind: LongFormKind?
        switch trackType {
        case "chapter": longFormKind = .audiobook
        case "episode": longFormKind = .podcastEpisode
        default: longFormKind = nil
        }
        let isTrack = trackType == "track"
        setLastTrackType(trackType)

        var isLikedResult: Bool? = cachedLastIsLiked
        var longFormInfo: LongFormInfo? = nil

        if !isTrack {
            isLikedResult = nil
            setLastIsLiked(nil)
        }

        if longFormKind != nil, let trackID, let longFormKind {
            let cacheKey = "\(trackType ?? "unknown")|\(trackID)"
            if let cached = longFormInfoCache[cacheKey] {
                longFormInfo = cached
            } else {
                // Return fallback immediately, fetch API data in background
                longFormInfo = makeFallbackLongFormInfo(
                    kind: longFormKind,
                    chapterTitle: title,
                    fallbackAlbum: album,
                    fallbackArtist: artist
                )
                fetchLongFormInfoAsync(
                    cacheKey: cacheKey,
                    id: trackID,
                    kind: longFormKind,
                    chapterTitle: title,
                    fallbackAlbum: album,
                    fallbackArtist: artist
                )
            }
        }

        if let trackID = trackID, isTrack, needsLikedLookup(for: trackID) {
            let semaphore = DispatchSemaphore(value: 0)

            SpotifyAuthManager.shared.checkIfTrackIsLiked(trackID: trackID) {
                isLiked in
                self.setLastIsLiked(isLiked)
                isLikedResult = isLiked
                semaphore.signal()
            }

            _ = semaphore.wait(timeout: .now() + 2)
            markLikedLookupDone(for: trackID)
        }

        return PlaybackInfo(
            artist: artist,
            title: title,
            isPlaying: isPlaying,
            imageURL: imageURL,
            totalTime: totalTime,
            currentTime: min(currentTime, totalTime),
            image: nil,
            isLiked: isLikedResult,
            longFormInfo: longFormInfo
        )
    }

    @discardableResult
    func togglePlayPause(onAsyncLaunchComplete: (() -> Void)? = nil) -> Bool {
        if isHiddenLaunchInFlight {
            launchHiddenAndPlay(completion: onAsyncLaunchComplete)
            return true
        }

        if !environment.isSpotifyRunning() {
            if preferences.hideSpotifyOnPlay {
                launchHiddenAndPlay(completion: onAsyncLaunchComplete)
                return true
            }
            _ = environment.runScript("tell application \"Spotify\" to play")
            return false
        }

        let currentState = environment.runScript("""
            tell application "Spotify"
                if it is running then
                    return (player state is playing) as string
                else
                    return "false"
                end if
            end tell
            """)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = (currentState == "true") ? "pause" : "play"
        _ = environment.runScript("tell application \"Spotify\" to \(command)")
        return false
    }

    private func launchHiddenAndPlay(completion: (() -> Void)?) {
        if let completion {
            pendingLaunchCompletions.append(completion)
        }
        guard !isHiddenLaunchInFlight else { return }
        isHiddenLaunchInFlight = true

        environment.launchBackground { [weak self] started in
            let handleStart = {
                guard let self else { return }
                guard started else {
                    self.finishHiddenLaunch(notifyCompletions: true)
                    return
                }

                let launchStartedAt = Date()
                var lastPlayProbeAt = Date.distantPast
                var didSendPlay = false
                var playSucceededAt: Date?

                func tick() {
                    guard self.isHiddenLaunchInFlight else { return }
                    let now = Date()

                    if self.environment.isSpotifyRunning(),
                        !self.environment.isSpotifyHidden()
                            || self.environment.hasVisibleWindow()
                    {
                        _ = self.environment.hideSpotify()
                    }

                    if !didSendPlay {
                        if self.environment.isFinishedLaunching(),
                            now.timeIntervalSince(lastPlayProbeAt)
                                >= self.environment.playProbeInterval
                        {
                            lastPlayProbeAt = now
                            if self.environment.playWhenReady() {
                                didSendPlay = true
                                playSucceededAt = now
                                _ = self.environment.hideSpotify()
                                self.drainPendingLaunchCompletions()
                            }
                        } else if now.timeIntervalSince(launchStartedAt)
                            >= self.environment.startupTimeout
                        {
                            self.finishHiddenLaunch(notifyCompletions: true)
                            return
                        }
                    } else if let playSucceededAt,
                        now.timeIntervalSince(playSucceededAt)
                            >= self.environment.postPlaySuppressionDuration
                    {
                        self.finishHiddenLaunch(notifyCompletions: false)
                        return
                    }

                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + self.environment.pollInterval
                    ) {
                        tick()
                    }
                }

                tick()
            }

            if Thread.isMainThread {
                handleStart()
            } else {
                DispatchQueue.main.async(execute: handleStart)
            }
        }
    }

    private func drainPendingLaunchCompletions() {
        let completions = pendingLaunchCompletions
        pendingLaunchCompletions.removeAll()
        for completion in completions {
            completion()
        }
    }

    private func finishHiddenLaunch(notifyCompletions: Bool) {
        isHiddenLaunchInFlight = false
        if notifyCompletions {
            drainPendingLaunchCompletions()
        } else {
            pendingLaunchCompletions.removeAll()
        }
    }

    func skipForward() {
        _ = runAppleScript("tell application \"Spotify\" to next track")
    }

    func skipBack() {
        _ = runAppleScript("tell application \"Spotify\" to previous track")
    }

    func updatePlaybackPosition(to seconds: Double) {
        _ = runAppleScript(
            "tell application \"Spotify\" to set player position to \(Int(seconds))"
        )
    }

    func openApp() {
        Sonar.openApp(bundleIdentifier: "com.spotify.client")
    }

    func toggleLiked() {
        guard let trackID = getCurrentTrackID(), cachedLastTrackType == "track"
        else { return }

        SpotifyAuthManager.shared.checkIfTrackIsLiked(trackID: trackID) {
            isLiked in
            guard let isLiked = isLiked else {
                DispatchQueue.main.async {
                    LoginWindowManager.showLoginWindow(with: self.preferences)
                }
                return
            }

            if isLiked {
                SpotifyAuthManager.shared.removeTrackFromLiked(trackID: trackID)
                self.setLastIsLiked(false)
            } else {
                SpotifyAuthManager.shared.addTrackToLiked(trackID: trackID)
                self.setLastIsLiked(true)
            }
        }
    }

    func likeTrack() {
        guard let trackID = getCurrentTrackID(), cachedLastTrackType == "track"
        else { return }

        SpotifyAuthManager.shared.checkIfTrackIsLiked(trackID: trackID) {
            isLiked in
            guard let isLiked = isLiked else {
                DispatchQueue.main.async {
                    LoginWindowManager.showLoginWindow(with: self.preferences)
                }
                return
            }

            if !isLiked {
                SpotifyAuthManager.shared.addTrackToLiked(trackID: trackID)
            }
            self.setLastIsLiked(true)
        }
    }

    func unlikeTrack() {
        guard let trackID = getCurrentTrackID(), cachedLastTrackType == "track"
        else { return }

        SpotifyAuthManager.shared.checkIfTrackIsLiked(trackID: trackID) {
            isLiked in
            guard let isLiked = isLiked else {
                DispatchQueue.main.async {
                    LoginWindowManager.showLoginWindow(with: self.preferences)
                }
                return
            }

            if isLiked {
                SpotifyAuthManager.shared.removeTrackFromLiked(trackID: trackID)
            }
            self.setLastIsLiked(false)
        }
    }

    private func getCurrentTrackID() -> String? {
        let script = """
                tell application "Spotify"
                    if it is running then
                        return id of current track
                    else
                        return "NOT_RUNNING"
                    end if
                end tell
            """
        guard let trackURI = runAppleScript(script),
            trackURI != "NOT_RUNNING"
        else {
            return nil
        }
        let components = trackURI.components(separatedBy: ":")
        setLastTrackType(components.count > 1 ? components[1] : nil)
        guard let trackID = components.last else { return nil }
        return trackID
    }

    private func makeFallbackLongFormInfo(
        kind: LongFormKind,
        chapterTitle: String,
        fallbackAlbum: String,
        fallbackArtist: String
    ) -> LongFormInfo {
        let authors =
            fallbackArtist.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        return LongFormInfo(
            kind: kind,
            title: fallbackAlbum.isEmpty ? chapterTitle : fallbackAlbum,
            authors: authors,
            segmentTitle: chapterTitle
        )
    }

    private func fetchLongFormInfoAsync(
        cacheKey: String,
        id: String,
        kind: LongFormKind,
        chapterTitle: String,
        fallbackAlbum: String,
        fallbackArtist: String
    ) {
        // Avoid duplicate fetches for the same track
        guard beginLongFormFetch(cacheKey) else { return }

        SpotifyAuthManager.shared.getAccessToken { [weak self] token in
            guard let self = self,
                let token = token,
                let url = self.makeLongFormURL(id: id, kind: kind)
            else {
                self?.endLongFormFetch(cacheKey)
                return
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(
                "Bearer \(token)",
                forHTTPHeaderField: "Authorization"
            )

            URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
                defer { self?.endLongFormFetch(cacheKey) }

                guard let self = self, let data = data, error == nil else { return }

                do {
                    let decoder = JSONDecoder()
                    decoder.keyDecodingStrategy = .convertFromSnakeCase
                    var fetchedInfo: LongFormInfo?

                    if kind == .audiobook {
                        let chapter = try decoder.decode(
                            SpotifyChapter.self,
                            from: data
                        )

                        if let audiobook = chapter.audiobook {
                            let authors =
                                audiobook.authors?.map { $0.name }.filter {
                                    !$0.isEmpty
                                } ?? []
                            fetchedInfo = LongFormInfo(
                                kind: .audiobook,
                                title: audiobook.name,
                                authors: authors,
                                segmentTitle: chapter.name.isEmpty
                                    ? chapterTitle : chapter.name
                            )
                        }
                    } else if kind == .podcastEpisode {
                        let episode = try decoder.decode(
                            SpotifyEpisode.self,
                            from: data
                        )
                        if let show = episode.show {
                            let authors = [show.publisher].compactMap { $0 }
                            fetchedInfo = LongFormInfo(
                                kind: .podcastEpisode,
                                title: show.name,
                                authors: authors,
                                segmentTitle: episode.name.isEmpty
                                    ? chapterTitle : episode.name
                            )
                        }
                    }

                    if let info = fetchedInfo {
                        self.longFormInfoCache[cacheKey] = info
                    }
                } catch {
                    // Ignore decoding failures, fallback metadata is already shown
                }
            }.resume()
        }
    }

    private func makeLongFormURL(id: String, kind: LongFormKind) -> URL? {
        switch kind {
        case .audiobook:
            return URL(
                string:
                    "https://api.spotify.com/v1/chapters/\(id)?market=from_token"
            )
        case .podcastEpisode:
            return URL(
                string:
                    "https://api.spotify.com/v1/episodes/\(id)?market=from_token"
            )
        }
    }

}

/// Thread-safe LRU. The controller is polled on a background queue and also
/// called from the main thread on user actions, so the backing dictionary and
/// order array must not be mutated concurrently.
private final class LRUCache<Key: Hashable, Value> {
    private let capacity: Int
    private let lock = NSLock()
    private var values: [Key: Value] = [:]
    private var order: [Key] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    subscript(key: Key) -> Value? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value(for: key)
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            if let value = newValue {
                setValue(value, for: key)
            } else {
                removeValue(for: key)
            }
        }
    }

    private func value(for key: Key) -> Value? {
        guard let value = values[key] else { return nil }
        touch(key)
        return value
    }

    private func setValue(_ value: Value, for key: Key) {
        values[key] = value
        touch(key)
        trimToCapacity()
    }

    private func removeValue(for key: Key) {
        values.removeValue(forKey: key)
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
    }

    private func touch(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    private func trimToCapacity() {
        while values.count > capacity, !order.isEmpty {
            let lruKey = order.removeFirst()
            values.removeValue(forKey: lruKey)
        }
    }
}

private struct SpotifyChapter: Decodable {
    let name: String
    let audiobook: SpotifySimplifiedAudiobook?
}

private struct SpotifyEpisode: Decodable {
    let name: String
    let show: SpotifyShow?
}

private struct SpotifyShow: Decodable {
    let name: String
    let publisher: String?
}

private struct SpotifySimplifiedAudiobook: Decodable {
    let name: String
    let authors: [SpotifyAuthor]?
}

private struct SpotifyAuthor: Decodable {
    let name: String
}
