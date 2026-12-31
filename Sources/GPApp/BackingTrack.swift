import Foundation
import AVFoundation
#if os(macOS)
import IOKit.pwr_mgt
#else
import UIKit
#endif

/// Local-audio backing track ("play along with the record", phase 1).
///
/// Synchronization model: `offsetMs` is the audio-file time at which
/// score quarter 0 (measure 1) falls. When playback starts at score
/// position S seconds (at speed 1), the player is cued to
/// `offset + S` and its rate is set to the practice speed, so a
/// slowed-down score and the recording stay locked. Pause/resume,
/// seeks, loop wraps and speed changes all re-cue through
/// `start(scoreSeconds:speed:countInSeconds:)` from DocumentStore.
///
/// Phase 2 (YouTube floating window) is intentionally not here: a
/// WKWebView + IFrame API player is feasible on both platforms, but
/// its clock cannot be sample-aligned and autoplay policies need a
/// user gesture, so it lands as a separate, video-as-master-clock
/// mode rather than a drop-in replacement for this player.
@MainActor
final class BackingTrackController: ObservableObject {
    @Published private(set) var fileName: String? = nil
    @Published private(set) var duration: Double = 0
    @Published var offsetMs: Double = 0
    /// Not @Published: DocumentStore forwards this object's
    /// objectWillChange to the whole view tree, so publishing
    /// every drag tick flickered the entire app. The slider
    /// reads/writes the plain value; only the player gain moves.
    var volume: Double = 0.9 {
        didSet { applyVolume() }
    }
    var muted: Bool = false {
        didSet { applyVolume() }
    }

    private var player: AVAudioPlayer?

    var isLoaded: Bool { player != nil }
    var isPlaying: Bool { player?.isPlaying ?? false }

    @discardableResult
    func load(url: URL, fileName: String) -> Bool {
        do {
            let newPlayer = try AVAudioPlayer(contentsOf: url)
            newPlayer.enableRate = true
            newPlayer.prepareToPlay()
            player?.stop()
            player = newPlayer
            self.fileName = fileName
            duration = newPlayer.duration
            applyVolume()
            return true
        } catch {
            return false
        }
    }

    func unload() {
        player?.stop()
        player = nil
        fileName = nil
        duration = 0
    }

    private func applyVolume() {
        guard let player else { return }
        let target = muted ? 0 : Float(min(1, max(0, volume)))
        // 30 ms fade while playing: drag ticks coalesce into a
        // smooth glide instead of stepped gain. Direct set when
        // paused/stopped so cueing starts at the exact level.
        if player.isPlaying {
            player.setVolume(target, fadeDuration: 0.03)
        } else {
            player.volume = target
        }
    }

    /// Cue and start in sync with the score.
    /// - scoreSeconds: score position in seconds at speed 1
    ///   (`score.seconds(atQuarter:)`).
    /// - speed: practice speed multiplier (player rate).
    /// - countInSeconds: real-time delay before the music starts.
    func start(scoreSeconds: Double, speed: Double,
               countInSeconds: Double = 0) {
        guard let player else { return }
        let rate = Float(min(2, max(0.5, speed)))
        var position = offsetMs / 1000 + scoreSeconds
        var delay = countInSeconds
        if position < 0 {
            // Recording starts after the score: wait, then play
            // from the top of the file.
            delay += -position / Double(rate)
            position = 0
        }
        if position >= player.duration {
            player.pause()
            return
        }
        player.rate = rate
        player.currentTime = position
        applyVolume()
        if delay > 0.01 {
            player.play(atTime: player.deviceCurrentTime + delay)
        } else {
            player.play()
        }
    }

    func pause() {
        player?.pause()
    }

    func resume(speed: Double) {
        guard let player else { return }
        player.rate = Float(min(2, max(0.5, speed)))
        applyVolume()
        player.play()
    }

    func stop() {
        player?.pause()
        player?.currentTime = max(0, offsetMs / 1000)
    }

    /// Live rate change without re-cueing (position stays put).
    func setRate(speed: Double) {
        player?.rate = Float(min(2, max(0.5, speed)))
    }
}

/// Keeps the display awake during practice: IOPMAssertion on macOS,
/// `isIdleTimerDisabled` on iOS. Reference-counted by a simple
/// enabled flag; safe to call repeatedly.
@MainActor
final class WakeLockController {
    private(set) var isEnabled = false
    #if os(macOS)
    private var assertionID: IOPMAssertionID = 0
    #endif

    deinit {
        #if os(macOS)
        if assertionID != 0 { IOPMAssertionRelease(assertionID) }
        #endif
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        #if os(macOS)
        if enabled {
            var newID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "InstPro practice" as CFString,
                &newID)
            guard result == kIOReturnSuccess else { return }
            assertionID = newID
            isEnabled = true
        } else {
            if assertionID != 0 { IOPMAssertionRelease(assertionID); assertionID = 0 }
            isEnabled = false
        }
        #else
        UIApplication.shared.isIdleTimerDisabled = enabled
        isEnabled = enabled
        #endif
    }
}
