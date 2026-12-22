import Foundation
import Testing
@testable import AutoPauseEngine

private func instantAdapter(_ fake: FakeSpotifyControl) -> SpotifyFadeAdapter {
    let adapter = SpotifyFadeAdapter(control: fake, mode: .instant)
    adapter.rereadDelay = 0
    return adapter
}

// MARK: - duck

@Test func duckPausesPlayingSpotify() {
    let fake = FakeSpotifyControl()
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    #expect(fake.calls.contains("pause"))
    #expect(adapter.isOwned)
}

@Test func duckTakesNoOwnershipWhenPaused() {
    // Manual pause BEFORE any duck: never take ownership -> never resume.
    let fake = FakeSpotifyControl()
    fake.state = .paused
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    #expect(!fake.calls.contains("pause"))
    #expect(!adapter.isOwned)
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
}

@Test func duckSkipsStoppedSpotify() {
    let fake = FakeSpotifyControl()
    fake.state = .stopped
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    #expect(!adapter.isOwned)
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
}

@Test func duckSkipsWhenPlayerGone() {
    let fake = FakeSpotifyControl()
    fake.pid = nil
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    #expect(!adapter.isOwned)
}

// MARK: - restore

@Test func restoreResumesOwnedPausedSpotify() {
    let fake = FakeSpotifyControl()
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    #expect(adapter.isOwned)
    fake.resetCalls()
    adapter.restoreSync()
    #expect(fake.calls.contains("play"))
    #expect(!adapter.isOwned)
}

@Test func noResumeAfterManualPause() {
    // Full story: duck while playing, user pauses manually?? — already paused
    // by us. The real manual-pause case: Spotify paused BEFORE duck (covered
    // above). Here: user quits (pid nil) after duck -> no play, relinquish.
    let fake = FakeSpotifyControl()
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    fake.pid = nil
    fake.resetCalls()
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
    #expect(!adapter.isOwned)
}

@Test func pidChangeRelinquishes() {
    // Spotify restarted mid-duck: new instance owns itself, never resumed.
    let fake = FakeSpotifyControl()
    let adapter = instantAdapter(fake)
    adapter.duckSync(source: "poll")
    fake.pid = 9999
    fake.resetCalls()
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
    #expect(!adapter.isOwned)
}

@Test func manualResumeRelinquishesWithoutReplay() {
    // User hit play themselves while ducked: restore volume, don't call play.
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .muteOnly)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0
    adapter.duckSync(source: "poll")
    fake.state = .playing // manual resume
    fake.resetCalls()
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
    #expect(!adapter.isOwned)
    #expect(fake.currentVolume == 70) // captured volume restored
}

@Test func manualVolumeChangePreservesUserVolume() {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .muteOnly)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "poll")
    #expect(fake.currentVolume == 0)
    fake.currentVolume = 42 // user moved the slider mid-duck
    fake.resetCalls()
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
    #expect(fake.currentVolume == 42) // preserved, not clobbered
    #expect(!adapter.isOwned)
}

// MARK: - modes

@Test func fadeModeFadesDownAndUp() {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .fadeAndPause, fadeOutDuration: 0.3, fadeInDuration: 0.3)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.05
    adapter.duckSync(source: "tap")
    #expect(fake.calls.contains("pause"))
    #expect(fake.currentVolume == 0)
    let downSteps = fake.volumesSet.filter { $0 < 70 }
    #expect(!downSteps.isEmpty) // gradual, not a single jump
    fake.resetCalls()
    adapter.restoreSync()
    #expect(fake.calls.contains("play"))
    #expect(fake.currentVolume == 70)
}

@Test func muteOnlyNeverPauses() {
    let fake = FakeSpotifyControl()
    let adapter = SpotifyFadeAdapter(control: fake, mode: .muteOnly)
    adapter.rereadDelay = 0
    adapter.duckSync(source: "poll")
    #expect(!fake.calls.contains("pause"))
    #expect(fake.currentVolume == 0)
    #expect(adapter.isOwned)
    adapter.restoreSync()
    #expect(!fake.calls.contains("play"))
    #expect(fake.currentVolume == 70)
}

// MARK: - SpotifyScript contract

@Test func scriptsUseExplicitPlayPauseWithTimeout() {
    #expect(SpotifyScript.play.contains("to play"))
    #expect(!SpotifyScript.play.contains("playpause"))
    #expect(SpotifyScript.pause.contains("to pause"))
    #expect(SpotifyScript.play.contains("with timeout of 4 seconds"))
    #expect(SpotifyScript.pause.contains("with timeout of 4 seconds"))
    #expect(SpotifyScript.playerState.contains("player state"))
}

@Test func scriptsParsePlayerState() {
    #expect(SpotifyScript.parseState("playing") == .playing)
    #expect(SpotifyScript.parseState("paused") == .paused)
    #expect(SpotifyScript.parseState("stopped") == .stopped)
    #expect(SpotifyScript.parseState(nil) == .unknown)
    #expect(SpotifyScript.parseState("weird") == .unknown)
}

@Test func scriptsClampVolume() {
    #expect(SpotifyScript.setVolume(150).contains("100"))
    #expect(SpotifyScript.setVolume(-5).contains("0"))
}

// MARK: - The fade-in starts at once

/// A fade-mode adapter that has already paused Spotify at `volume`.
private func duckedFadeAdapter(_ fake: FakeSpotifyControl, volume: Int, fadeIn: TimeInterval) -> SpotifyFadeAdapter {
    fake.currentVolume = volume
    let adapter = SpotifyFadeAdapter(control: fake, mode: .fadeAndPause, fadeOutDuration: 0, fadeInDuration: fadeIn)
    adapter.rereadDelay = 0
    adapter.fadeStepInterval = 0.01
    adapter.duckSync(source: "tap")
    fake.resetCalls()
    return adapter
}

@Test func fadeInDoesNotWaitAfterPlay() {
    let fake = FakeSpotifyControl()
    let adapter = duckedFadeAdapter(fake, volume: 60, fadeIn: 0.1)
    // Far longer than the fade, so a settle wait after `play` cannot hide.
    adapter.rereadDelay = 5
    let start = Date()
    adapter.restoreSync()
    #expect(Date().timeIntervalSince(start) < 4)
    #expect(fake.currentVolume == 60)
}

@Test func fadeInSkipsTheSilentVolumesAndStaysSmooth() throws {
    let fake = FakeSpotifyControl()
    let adapter = duckedFadeAdapter(fake, volume: 60, fadeIn: 0.2)
    adapter.restoreSync()
    let first = try #require(fake.volumesSet.first)
    #expect(first > SpotifyFadeAdapter.silentVolume, "the first step is silent: \(fake.volumesSet)")
    // No jump: from the silent range up, each step is one twentieth of the way.
    let path = [SpotifyFadeAdapter.silentVolume] + fake.volumesSet
    #expect(zip(path, path.dropFirst()).allSatisfy { (0...3).contains($1 - $0) }, "\(path)")
    #expect(path.last == 60)
}

@Test(arguments: [0, 4, 10, 11])
func fadeInNeverGoesAboveAQuietUserVolume(volume: Int) {
    let fake = FakeSpotifyControl()
    let adapter = duckedFadeAdapter(fake, volume: volume, fadeIn: 0.1)
    adapter.restoreSync()
    #expect(fake.volumesSet.allSatisfy { $0 <= volume }, "\(fake.volumesSet)")
    #expect(fake.currentVolume == volume)
    #expect(!adapter.isOwned)
}

@Test func aDuckRightAfterPlayStillWinsAndKeepsTheUsersVolume() {
    // The duck lands on the first fade step, straight after `play`, while
    // Spotify still reports "paused".
    let fake = FakeSpotifyControl()
    let adapter = duckedFadeAdapter(fake, volume: 60, fadeIn: 0.2)
    adapter.rereadDelay = 0.3
    let fired = Locked(false)
    fake.volumeSetHook = { [weak adapter] _ in
        guard fired.setOnce() else { return }
        fake.state = .paused
        let playingAt = Date().addingTimeInterval(0.05)
        fake.rereadHook = {
            guard Date() >= playingAt else { return }
            fake.rereadHook = nil
            fake.state = .playing
        }
        adapter?.duck(source: "tap")
    }
    adapter.restore()
    adapter.waitUntilIdleForTesting()
    #expect(fake.state == .paused)
    #expect(fake.currentVolume == 0)
    adapter.restoreSync()
    #expect(fake.state == .playing)
    #expect(fake.currentVolume == 60)
}
