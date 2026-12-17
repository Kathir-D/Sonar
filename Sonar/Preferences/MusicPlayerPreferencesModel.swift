import Combine
import Foundation

class MusicPlayerPreferencesModel: ObservableObject {
    @Published var preferredMusicApp: PreferredPlayer {
        didSet {
            defaults.set(
                preferredMusicApp.rawValue,
                forKey: "musicPlayer.preferredMusicApp"
            )
        }
    }

    @Published var likingEnabled: Bool {
        didSet {
            defaults.set(
                likingEnabled,
                forKey: "musicPlayer.likingEnabled"
            )
        }
    }

    @Published var spotifyClientID: String? {
        didSet {
            defaults.set(
                spotifyClientID,
                forKey: "spotify.clientID"
            )
        }
    }

    @Published var longFormTitleStyle: LongFormTitleStyle {
        didSet {
            defaults.set(
                longFormTitleStyle.rawValue,
                forKey: "spotify.longFormTitleStyle"
            )
        }
    }

    @Published var hideSpotifyOnPlay: Bool {
        didSet {
            defaults.set(
                hideSpotifyOnPlay,
                forKey: "spotify.hideOnPlay"
            )
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawValue = defaults.string(
            forKey: "musicPlayer.preferredMusicApp"
        ),
            let app = PreferredPlayer(rawValue: rawValue)
        {
            preferredMusicApp = app
        } else {
            // Sonar is Spotify-only; legacy "automatic"/"appleMusic"
            // values no longer decode and fall through to Spotify here.
            preferredMusicApp = .spotify
        }

        likingEnabled =
            defaults.object(forKey: "musicPlayer.likingEnabled") as? Bool ?? true

        spotifyClientID = defaults.string(forKey: "spotify.clientID")

        if let storedRaw = defaults.string(
            forKey: "spotify.longFormTitleStyle"
        ), let storedStyle = LongFormTitleStyle(rawValue: storedRaw) {
            longFormTitleStyle = storedStyle
        } else if let legacyAppend =
            defaults.object(
                forKey: "spotify.showAudiobookChapterInTitle"
            ) as? Bool
        {
            longFormTitleStyle =
                legacyAppend ? .titleAndSegment : .titleOnly
        } else {
            longFormTitleStyle = .titleOnly
        }

        hideSpotifyOnPlay =
            defaults.object(forKey: "spotify.hideOnPlay") as? Bool ?? false
    }
}
