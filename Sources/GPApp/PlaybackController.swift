import Foundation
import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// Lock-protected peak holder for the master meter tap
/// (written on the audio render thread, read on main).
private final class MasterPeakBox: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Float = 0
    private var updatedAt = Date.distantPast
    func update(_ value: Float) {
        lock.lock()
        peak = value
        updatedAt = Date()
        lock.unlock()
    }
    func level() -> Double {
        lock.lock()
        defer { lock.unlock() }
        let age = Date().timeIntervalSince(updatedAt)
        if age > 0.3 { return 0 }
        return Double(peak) * exp(-age * 6)
    }
}

/// Coalescing gain ramp for volume faders. A drag fires dozens of
/// value changes per second; writing each one straight to a node's
/// `volume` steps the gain audibly (zipper noise) and, when the
/// value lives in an @Published property, invalidates the whole
/// view tree per tick — the "drag volume, whole app flickers and
/// sound stutters" bug. Instead the fader only records a target
/// here; a short timer walks the applied gain to it over ~24 ms,
/// retargeting from the current value on every new tick, so a
/// continuous drag is one smooth glide and touches nothing but
/// the gain parameter of already-running nodes (no graph rebuild,
/// no re-render, no publish).
@MainActor
final class GainRamp {
    private let apply: (Float) -> Void
    private(set) var current: Float
    private var start: Float
    private var target: Float
    private var startTime = Date.distantPast
    private var duration: TimeInterval = 0.024
    private var timer: Timer?

    init(initial: Float, apply: @escaping (Float) -> Void) {
        self.current = initial
        self.start = initial
        self.target = initial
        self.apply = apply
    }

    deinit { timer?.invalidate() }

    /// Glide to `value` over `duration` (10-30 ms); repeated calls
    /// during a drag coalesce into the in-flight ramp.
    func setTarget(_ value: Float, duration: TimeInterval = 0.024) {
        guard value.isFinite else { return }
        if timer == nil, abs(value - current) < 0.0005 {
            current = value
            target = value
            apply(value)
            return
        }
        start = current
        target = value
        self.duration = max(0.01, min(0.03, duration))
        startTime = Date()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.006, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        // Common modes so the ramp keeps gliding while the user
        // is tracking the fader (event-tracking run loop mode).
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Snap immediately (graph build / play start) and cancel any
    /// in-flight ramp so it cannot fight the new graph.
    func setImmediate(_ value: Float) {
        timer?.invalidate()
        timer = nil
        current = value
        start = value
        target = value
        apply(value)
    }

    private func step() {
        let elapsed = Date().timeIntervalSince(startTime)
        let fraction = duration > 0
            ? min(1, elapsed / duration) : 1
        current = start + (target - start) * Float(fraction)
        apply(current)
        if fraction >= 1 {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// Streaming playback: renders the score in short windows behind the
/// playhead (first window 1 s, then 4 s windows kept ~12 s ahead) so
/// the first sound arrives in well under 300 ms instead of after a
/// whole-song offline render.
///
/// Position publishing is split in two, which is what keeps the UI
/// smooth: `currentQuarter` is a *coarse* @Published value updated at
/// ~15 Hz for the LCD / fretboard / chord / mixer meters, while the
/// score cursor reads `interpolatedQuarter(at:)` from a 60 fps
/// TimelineView and interpolates continuously from the audio clock
/// without publishing anything. Previously a 30 Hz timer published
/// every tick and DocumentStore forwarded each publish to the whole
/// view tree, so the full-score Canvas redrew 30x/s and the cursor
/// still stepped in 33 ms jumps — the visible stutter / eye-strain.
///
/// The whole audio graph is rebuilt when a new score loads (audit B3:
/// stale chains after switching scores crashed the web version).
@MainActor
final class PlaybackController: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var isPaused = false
    /// True only until the first window is scheduled (or if the
    /// producer ever falls behind), not for the whole song render.
    @Published private(set) var isRendering = false
    @Published private(set) var currentQuarter: Double = 0
    /// Last audio-engine failure, for UI state. Playback never
    /// reports "playing" while the engine failed to start: the
    /// failure lands here (and in `onEngineFailure`) and the
    /// transport stops instead of running silently.
    @Published private(set) var engineError: String? = nil
    /// Called once per engine failure (DocumentStore toasts it).
    var onEngineFailure: (@MainActor (String) -> Void)?
    @Published private(set) var currentMeasure: Int = 0
    @Published private(set) var iteration: Int = 0

    /// Called when a loop iteration wraps (speed trainer hook).
    var onLoopIteration: (@MainActor (Int) -> Void)?
    /// Called when playback reaches the end on its own (backing
    /// track / wake-lock coordination in DocumentStore).
    var onFinished: (@MainActor () -> Void)?
    /// Non-publishing playhead callback at the internal 30 Hz tick
    /// rate, for note-feedback judging, which needs finer timing
    /// than the 15 Hz coarse publish but must not invalidate views.
    var onPlayheadTick: (@MainActor (Double) -> Void)?

    /// Seconds since this performance started, count-in included
    /// (not wrapped at loop iterations).
    var performanceElapsed: Double { elapsedSeconds() }
    /// True while count-in clicks are playing before the music.
    var isInCountIn: Bool {
        isPlaying && elapsedSeconds() < (plan?.countInSeconds ?? 0)
    }
    /// Count-in seconds still to run (0 once the music started or
    /// when stopped). Lets DocumentStore re-sync the backing track
    /// and AU-instrument schedule after a plugin graph rebuild
    /// without replaying the count-in from the top.
    var countInRemainingSeconds: Double {
        max(0, (plan?.countInSeconds ?? 0) - elapsedSeconds())
    }

    /// Continuous musical position at `date`, interpolated from the
    /// audio clock (startedAt + plan tempo map, loop-wrapped). Pure
    /// read: publishes nothing, so a 60 fps cursor layer can call it
    /// every frame. Falls back to the coarse published value when
    /// paused / stopped / not yet started.
    func interpolatedQuarter(at date: Date) -> Double {
        guard isPlaying, let plan, let startedAt else {
            return currentQuarter
        }
        // Sample-clock position when available (see
        // sampleElapsedSeconds), wall clock only as fallback.
        // Cursor follows the sound actually heard: subtract the
        // output device latency (alphaTab does the same), so the
        // playhead does not run ahead of the audio on sound cards.
        // The latency is the cached value, never a live query:
        // `presentationLatency` is a synchronous CoreAudio IPC
        // (dispatch barrier + mach_msg to the HAL proxy), and
        // reading it here blocked the main thread for ~13% of a
        // 2026-12-31 playback sample (208/1539 samples, sound
        // card attached) at 60 fps from the cursor layer alone.
        // It only changes when the engine/device changes, which
        // is exactly when the cache is refreshed (engine start /
        // graph rebuild / device switch / configuration change).
        var elapsed = (sampleElapsedSeconds()
            ?? date.timeIntervalSince(startedAt))
            - cachedPresentationLatency
        if loop, plan.totalSeconds > 0 {
            elapsed = elapsed.truncatingRemainder(
                dividingBy: plan.totalSeconds)
        }
        return plan.quarter(atSeconds: max(0, elapsed))
    }

    private var engine = AVAudioEngine()
    /// macOS output device chosen by the user (nil = system
    /// default). Saved across graph rebuilds: buildGraph creates
    /// a fresh AVAudioEngine, which would otherwise silently
    /// fall back to the default output (the "output device
    /// selected, no sound" bug), so every new engine and every
    /// engine start re-applies and read-back-verifies it.
    private var selectedOutputDeviceID: UInt32?
    /// Output latency for the cursor, queried once per
    /// engine/device configuration (see interpolatedQuarter).
    /// Nil = not yet queried for the current engine; refreshed
    /// by `startEngineIfNeeded` once the engine is running.
    private var cachedPresentationLatencyValue: Double?
    private var cachedPresentationLatency: Double {
        cachedPresentationLatencyValue ?? 0
    }
    /// One live latency query, for engine/device transitions
    /// only -- never from the per-frame cursor path.
    private func refreshPresentationLatency() {
        let latency = engine.outputNode.presentationLatency
        cachedPresentationLatencyValue =
            latency.isFinite ? max(0, latency) : 0
    }
    private var configurationChangeObserver: NSObjectProtocol?
    private var player = AVAudioPlayerNode()
    private var previewPlayer = AVAudioPlayerNode()
    private var session: RenderSession?
    private var plan: RenderPlan?
    private var measureStarts: [Double] = []
    private var loop = false
    private var startedAt: Date?
    private var pausedElapsed: Double = 0
    /// Plan-seconds offset of player sample time 0 for the
    /// current performance (0 fresh, snapshot offset on a
    /// plugin-rebuild resume). The transport clock reads the
    /// player node's sample time -- the actual render clock --
    /// instead of guessing when the first buffer started
    /// sounding (the old startedAt = now + 0.06).
    private var clockBaseSeconds: Double?
    /// Master-output peak from a tap on the main mixer (the
    /// real signal, post-fader), for the master meter.
    private let masterPeak = MasterPeakBox()

    /// True master output level (signal tap, peak of the last
    /// rendered buffers), 0...1+.
    var outputPeakLevel: Double { masterPeak.level() }

    /// Signal-driven per-track level at the playhead, from the
    /// render session's peak envelope (includes track gain,
    /// pan and master gain; the accompaniment fader is applied
    /// by the caller). AU-instrument tracks render outside the
    /// session, so they fall back to the master tap level.
    func trackLevel(trackIndex: Int) -> Double {
        guard isPlaying, let plan, let session else { return 0 }
        var elapsed = elapsedSeconds()
        if loop, plan.totalSeconds > 0 {
            elapsed = elapsed.truncatingRemainder(
                dividingBy: plan.totalSeconds)
        }
        let level = session.trackPeakLevel(
            trackIndex: trackIndex, atSeconds: elapsed)
        return level > 0 ? level : outputPeakLevel
    }

    /// Elapsed plan seconds from the player node's sample
    /// clock, or nil when it is not running yet / implausible
    /// (timeline reset), in which case callers use wall time.
    private func sampleElapsedSeconds() -> Double? {
        guard let clockBaseSeconds,
              let nodeTime = player.lastRenderTime,
              let playerTime = player.playerTime(
                  forNodeTime: nodeTime),
              playerTime.sampleTime >= 0,
              playerTime.sampleRate > 0 else { return nil }
        let elapsed = clockBaseSeconds
            + Double(playerTime.sampleTime) / playerTime.sampleRate
        // Sanity: the sample clock and the wall clock must
        // roughly agree; a large gap means the player timeline
        // was reset under us.
        if let startedAt,
           abs(elapsed - Date().timeIntervalSince(startedAt)) > 2 {
            return nil
        }
        return elapsed
    }
    private var timer: Timer?
    private var generation = 0
    private var lastIteration = 0

    // Streaming producer state (main-actor confined; rendering itself
    // happens on a detached task).
    private var producerTask: Task<Void, Never>?
    private var nextChunkIndex = 0
    /// Plan-seconds offset chunk 0 starts at. 0 for a fresh play;
    /// the snapshot offset when a plugin graph rebuild resumes a
    /// performance mid-plan (reset to 0 at the next loop wrap, so
    /// later iterations cover the whole loop again).
    private var chunkBaseSeconds: Double = 0
    /// True until the first window of a performance (or of a
    /// plugin-rebuild resume) is scheduled on the player node.
    private var awaitingFirstChunk = false
    /// Snapshot elapsed seconds a plugin-rebuild resume must
    /// continue from, consumed by the first scheduled window;
    /// `pendingResumePaused` keeps a paused performance paused.
    private var pendingResumeElapsed: Double?
    private var pendingResumePaused = false
    /// Total seconds queued on the player node across loop iterations.
    private var scheduledAbsolute: Double = 0
    private var finishedScheduling = false
    /// Loop windows are cached so iterations after the first are free,
    /// byte-capped: a whole 4-minute song of stereo Float buffers is
    /// ~85 MB, which must not stay resident just because loop is on.
    /// One cached loop window: premix buffer plus one stem
    /// buffer per plugin-channel track rendered separately.
    private struct CachedChunk {
        var premix: AVAudioPCMBuffer
        var stems: [Int: AVAudioPCMBuffer]
        var bytes: Int {
            ([premix] + Array(stems.values)).reduce(0) {
                $0 + Int($1.frameLength)
                    * Int($1.format.channelCount)
                    * MemoryLayout<Float>.size
            }
        }
    }
    private var chunkCache: [Int: CachedChunk] = [:]
    private var chunkCacheOrder: [Int] = []
    private var chunkCacheBytes = 0
    /// 32 MiB tier (was 64): a 4 s stereo chunk is ~1.4 MiB, so
    /// this still holds ~22 premix chunks (~90 s of loop) or a
    /// typical few-bar practice loop with several stems; longer
    /// loops simply re-render evicted chunks, as before. Part of
    /// the 184 MiB total cache ceiling (see SampleLibrary).
    private static let chunkCacheByteCap = 32 * 1024 * 1024
    /// Last coarse-publish time (15 Hz throttle for @Published).
    private var lastCoarsePublish = Date.distantPast

    /// Accompaniment volume, applied live on the player node. The render
    /// master gain already includes compensation; this multiplies it
    /// (audit B5: the slider must not be overwritten on play).
    var accompanimentVolume: Float = 0.85 {
        didSet { volumeRamp.setTarget(accompanimentVolume) }
    }

    /// Master fader gain, ramped/coalesced (see GainRamp). The
    /// closure reads the current nodes each step, so a graph
    /// rebuild mid-drag lands on the new player/mixers.
    private lazy var volumeRamp = GainRamp(
        initial: accompanimentVolume) { [weak self] value in
        guard let self else { return }
        player.volume = value
        // Track plugin channels follow the same fader as the
        // premix (AU instruments previously ignored it).
        for mixer in channelMixerNodes.values {
            mixer.volume = value
        }
    }

    private static let firstChunkSeconds = 1.0
    private static let chunkSeconds = 4.0
    private nonisolated static let aheadSeconds = 12.0

    init() {
        buildGraph()
        #if os(macOS)
        // The engine posts this when its I/O device changes
        // under it (default-device switch, device unplugged,
        // aggregate rebind). The observer is registered once
        // and identity-checks the posting engine, so graph
        // rebuilds (fresh engine objects) need no re-register.
        configurationChangeObserver = NotificationCenter.default
            .addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: nil, queue: .main) { [weak self] note in
                guard let changed = note.object as? AVAudioEngine
                else { return }
                Task { @MainActor in
                    guard let self, changed === self.engine else {
                        return
                    }
                    self.handleEngineConfigurationChange()
                }
            }
        #endif
    }
    // No deinit observer removal: the closure captures self
    // weakly and identity-checks the engine, and this
    // controller lives for the app's lifetime.

    /// Hosted Audio Units (PluginHost): master effect chain
    /// after the premix player, plus one plugin channel per
    /// track that has an AU instrument and/or AU effects
    /// (source -> serial effects -> channel mixer -> PDC delay
    /// -> main mixer). Tracks with effects but no active
    /// instrument get a stem player node as their source,
    /// scheduled in lockstep with the premix player; tracks
    /// with neither stay in the premix. Units are re-attached
    /// on every graph rebuild; they must be detached from the
    /// old engine first (a node belongs to one engine at a time).
    private var pluginWiring = PlaybackPluginWiring(
        masterEffects: [], channels: [], renderCompensation: 0)
    /// PDC delay lines (PluginHost): one after the master chain
    /// on the render path, one after each track channel.
    /// Always in the graph (delayTime 0 = transparent) so
    /// compensation changes retime live instead of
    /// rebuilding/stopping playback.
    private var renderDelayNode: AVAudioUnitDelay?
    private var channelDelayNodes: [Int: AVAudioUnitDelay] = [:]
    private var channelMixerNodes: [Int: AVAudioMixerNode] = [:]
    private var stemPlayers: [Int: AVAudioPlayerNode] = [:]

    private static func makeDelayNode(seconds: Double)
        -> AVAudioUnitDelay {
        let node = AVAudioUnitDelay()
        // AVAudioUnitDelay caps delayTime at 2 s.
        node.delayTime = min(max(0, seconds), 2)
        node.feedback = 0
        node.wetDryMix = 100
        node.lowPassCutoff = 20000
        return node
    }

    /// - Parameters updatedMutedTracks / updatedExcludedTracks /
    ///   updatedStemTracks: render routing after the plugin
    ///   change (DocumentStore recomputes it: a track that
    ///   gained/lost a plugin channel must leave/enter the
    ///   premix, and a stem track must start/stop rendering
    ///   separately). Nil keeps the performance's sets.
    /// - Returns: true when the graph was rebuilt (units changed),
    ///   false for a compensation-only retime (bypass/latency/PDC),
    ///   which never interrupts playback.
    ///
    /// A rebuild snapshot-restores the transport: exact playhead
    /// quarter/measure, elapsed clock (count-in and loop phase
    /// included), iteration, and playing/paused state all survive,
    /// so adding/removing a plugin mid-song continues from the
    /// same spot instead of stopping and leaving the next play
    /// press to restart from the Logic-style start point (usually
    /// measure 1). `isPlaying`/`isPaused` are never toggled during
    /// the rebuild, so follow-scroll does not yank the score view.
    @discardableResult
    func setPluginUnits(wiring: PlaybackPluginWiring,
                        updatedMutedTracks: Set<Int>? = nil,
                        updatedExcludedTracks: Set<Int>? = nil,
                        updatedStemTracks: Set<Int>? = nil) -> Bool {
        if wiring.hasSameUnits(as: pluginWiring) {
            // Compensation-only change (effect bypass/latency/
            // PDC toggle): retime the delay lines in place,
            // playback continues uninterrupted.
            pluginWiring = wiring
            renderDelayNode?.delayTime = min(
                max(0, wiring.renderCompensation), 2)
            for channel in wiring.channels {
                channelDelayNodes[channel.trackIndex]?.delayTime =
                    min(max(0, channel.compensation), 2)
            }
            return false
        }
        // Snapshot the transport before the graph comes down. The
        // exact interpolated quarter, not the coarse published one
        // (up to 1/15 s stale). `isRendering` with a live session
        // means play was pressed and the first window is still
        // rendering: that performance intends to play.
        let snapshotSession = session
        let wasPaused = isPaused
        let wasPlaying = !wasPaused
            && (isPlaying || (isRendering && snapshotSession != nil))
        let snapshotQuarter = interpolatedQuarter(at: Date())
        let snapshotElapsed = elapsedSeconds()
        let snapshotIteration = iteration
        let snapshotLastIteration = lastIteration
        let snapshotLoop = loop
        let routingChanged = snapshotSession != nil && (
            (updatedMutedTracks != nil
                && updatedMutedTracks
                    != snapshotSession?.options.mutedTracks)
            || (updatedExcludedTracks != nil
                && updatedExcludedTracks
                    != snapshotSession?.options.excludedTracks)
            || (updatedStemTracks != nil
                && updatedStemTracks
                    != snapshotSession?.options.stemTrackIndexes))
        stopInternal(resetPosition: false, keepTransportState: true,
                     keepChunkCache: !routingChanged)
        detachPluginUnits()
        pluginWiring = wiring
        if engine.isRunning { engine.stop() }
        buildGraph()
        // Restore the cursor exactly where it was, even when idle
        // (stopped/finished performances keep their playhead too).
        currentQuarter = snapshotQuarter
        updateMeasure()
        iteration = snapshotIteration
        lastIteration = snapshotLastIteration
        guard let snapshotSession, wasPlaying || wasPaused else {
            // Nothing was playing: transport flags were already
            // false and stay false; only the graph changed.
            if isPlaying { isPlaying = false }
            if isPaused { isPaused = false }
            return true
        }
        // Resume the same performance from the snapshot offset:
        // same score/options (routing sets updated if a track
        // gained/lost a plugin channel, which re-renders the
        // windows; plan timing is routing-independent, so the
        // clock mapping is unchanged), producer restarted at
        // the offset within the plan, clock backdated when the
        // first window lands.
        var options = snapshotSession.options
        if routingChanged {
            if let updatedMutedTracks {
                options.mutedTracks = updatedMutedTracks
            }
            if let updatedExcludedTracks {
                options.excludedTracks = updatedExcludedTracks
            }
            if let updatedStemTracks {
                options.stemTrackIndexes = updatedStemTracks
            }
        }
        let renderSession = routingChanged
            ? RenderSession(score: snapshotSession.score,
                            options: options)
            : snapshotSession
        session = renderSession
        plan = renderSession.plan
        loop = snapshotLoop
        generation += 1
        let currentGeneration = generation
        let total = renderSession.plan.totalSeconds
        chunkBaseSeconds = snapshotLoop && total > 0
            ? snapshotElapsed.truncatingRemainder(dividingBy: total)
            : min(max(0, snapshotElapsed), total)
        if !snapshotLoop, chunkBaseSeconds >= total - 0.001 {
            // Snapshot landed in the final tail instant: the
            // performance is over, finish it instead of resuming
            // a producer with nothing left to schedule.
            isRendering = false
            if isPlaying { isPlaying = false }
            if isPaused { isPaused = false }
            onFinished?()
            return true
        }
        nextChunkIndex = 0
        scheduledAbsolute = snapshotElapsed
        finishedScheduling = false
        // Freeze the clock at the snapshot until the first window
        // lands: elapsedSeconds()/interpolatedQuarter fall back to
        // pausedElapsed/currentQuarter while startedAt is nil.
        pausedElapsed = snapshotElapsed
        startedAt = nil
        pendingResumeElapsed = snapshotElapsed
        pendingResumePaused = wasPaused
        awaitingFirstChunk = true
        isRendering = true
        if wasPlaying, !startEngineIfNeeded() {
            isRendering = false
            isPlaying = false
            isPaused = false
            pendingResumeElapsed = nil
            pendingResumePaused = false
            awaitingFirstChunk = false
            session = nil
            plan = nil
            return true
        }
        volumeRamp.setImmediate(accompanimentVolume)
        startProducer(session: renderSession,
                      generation: currentGeneration)
        return true
    }

    private func detachPluginUnits() {
        let units = pluginWiring.masterEffects
            + pluginWiring.channels.flatMap { channel in
                (channel.instrument.map { [$0] } ?? [])
                    + channel.effects
            }
        for unit in units where unit.engine === engine {
            engine.detach(unit)
        }
        if let renderDelayNode, renderDelayNode.engine === engine {
            engine.detach(renderDelayNode)
        }
        for node in channelDelayNodes.values
        where node.engine === engine {
            engine.detach(node)
        }
        for node in channelMixerNodes.values
        where node.engine === engine {
            engine.detach(node)
        }
        for node in stemPlayers.values where node.engine === engine {
            engine.detach(node)
        }
        renderDelayNode = nil
        channelDelayNodes = [:]
        channelMixerNodes = [:]
        stemPlayers = [:]
    }

    private func buildGraph() {
        engine = AVAudioEngine()
        // Fresh engine: the old engine's latency no longer
        // applies; re-queried on the next engine start.
        cachedPresentationLatencyValue = nil
        player = AVAudioPlayerNode()
        previewPlayer = AVAudioPlayerNode()
        engine.attach(player)
        engine.attach(previewPlayer)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100,
                                   channels: 2)
        // Premix player -> [AU master effects...] -> PDC delay
        // -> main mixer. AU connections use a nil format so each
        // unit negotiates its own channel layout; the engine
        // inserts converters.
        var chainTail: AVAudioNode = player
        for unit in pluginWiring.masterEffects {
            engine.attach(unit)
            engine.connect(chainTail, to: unit,
                           format: chainTail === player ? format : nil)
            chainTail = unit
        }
        // PDC delay line on the render path, after the master
        // chain, aligning the mix with the track channels.
        let renderDelay = Self.makeDelayNode(
            seconds: pluginWiring.renderCompensation)
        engine.attach(renderDelay)
        engine.connect(chainTail, to: renderDelay,
                       format: chainTail === player ? format : nil)
        engine.connect(renderDelay, to: engine.mainMixerNode,
                       format: nil)
        renderDelayNode = renderDelay
        engine.connect(previewPlayer, to: engine.mainMixerNode,
                       format: format)
        // Per-track plugin channels: source (AU instrument, or
        // a stem player rendering that track's samples) ->
        // [track AU effects serially...] -> channel mixer
        // (accompaniment fader) -> PDC delay -> main mixer.
        // Each track's chain is independent; adding effects to
        // one track never touches another track's path.
        channelDelayNodes = [:]
        channelMixerNodes = [:]
        stemPlayers = [:]
        for channel in pluginWiring.channels {
            var tail: AVAudioNode
            if let instrument = channel.instrument {
                engine.attach(instrument)
                tail = instrument
            } else {
                let stem = AVAudioPlayerNode()
                engine.attach(stem)
                stemPlayers[channel.trackIndex] = stem
                tail = stem
            }
            for unit in channel.effects {
                engine.attach(unit)
                engine.connect(tail, to: unit,
                               format: tail is AVAudioPlayerNode
                                   ? format : nil)
                tail = unit
            }
            let mixer = AVAudioMixerNode()
            mixer.volume = accompanimentVolume
            engine.attach(mixer)
            engine.connect(tail, to: mixer,
                           format: tail is AVAudioPlayerNode
                               ? format : nil)
            let delay = Self.makeDelayNode(
                seconds: channel.compensation)
            engine.attach(delay)
            engine.connect(mixer, to: delay, format: nil)
            engine.connect(delay, to: engine.mainMixerNode,
                           format: nil)
            channelMixerNodes[channel.trackIndex] = mixer
            channelDelayNodes[channel.trackIndex] = delay
        }
        volumeRamp.setImmediate(accompanimentVolume)
        // Master meter tap: peak of the actual output signal.
        let peakBox = masterPeak
        engine.mainMixerNode.installTap(
            onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let channels = buffer.floatChannelData else {
                return
            }
            var peak: Float = 0
            let frames = Int(buffer.frameLength)
            for channel in 0..<Int(buffer.format.channelCount) {
                let samples = channels[channel]
                for frame in 0..<frames {
                    peak = max(peak, abs(samples[frame]))
                }
            }
            peakBox.update(peak)
        }
        #if os(macOS)
        // A fresh engine starts on the system default output;
        // re-apply the user's selected device (verified by
        // read-back, failure lands in engineError) so a graph
        // rebuild never silently reroutes playback.
        applySelectedOutputDevice(reportFailure: false)
        #endif
    }

    /// Full reset for a newly loaded score: stop, drop buffers, rebuild
    /// the graph so no state from the previous score leaks through.
    func resetForNewScore() {
        stopInternal(resetPosition: true)
        if engine.isRunning { engine.stop() }
        detachPluginUnits()
        buildGraph()
    }

    /// Start the engine ahead of the first play press (macOS only;
    /// on iOS the audio session is left alone until playback).
    func warmUp() {
        #if os(macOS)
        startEngineIfNeeded(reportFailure: false)
        #endif
    }

    func play(score: Score, options: RenderOptions, loop: Bool) {
        stopInternal(resetPosition: false)
        generation += 1
        let currentGeneration = generation
        isRendering = true
        self.loop = loop
        measureStarts = score.measureStartQuarters()
        currentQuarter = options.startQuarter
        updateMeasure()
        iteration = 0
        lastIteration = 0

        let renderSession = RenderSession(score: score, options: options)
        session = renderSession
        plan = renderSession.plan
        chunkBaseSeconds = 0
        nextChunkIndex = 0
        scheduledAbsolute = 0
        finishedScheduling = false
        awaitingFirstChunk = true
        clearChunkCache()
        guard startEngineIfNeeded() else {
            // Engine failed: do not enter a silent "playing"
            // state or burn CPU rendering inaudible windows.
            isRendering = false
            awaitingFirstChunk = false
            session = nil
            plan = nil
            return
        }
        volumeRamp.setImmediate(accompanimentVolume)
        startProducer(session: renderSession,
                      generation: currentGeneration)
    }

    /// Producer: render windows ahead of the playhead, schedule
    /// them gaplessly on the player node. The first 1 s window is
    /// rendered at user-initiated priority and starts playback as
    /// soon as it lands; the rest stream in behind it. Shared by
    /// play() and the plugin-rebuild resume (which starts the
    /// producer at a mid-plan chunkBaseSeconds offset).
    private func startProducer(session renderSession: RenderSession,
                               generation currentGeneration: Int) {
        // Weak self throughout: the producer must not keep the
        // controller (and its engine/graph) alive for the whole
        // song. Each hop re-acquires it briefly; if it is gone
        // the loop exits.
        producerTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let state = await self?.producerState(
                    generation: currentGeneration) else { return }
                if state.finished {
                    if state.loop {
                        await self?.wrapLoop(
                            generation: currentGeneration)
                        continue
                    }
                    return
                }
                if state.ahead >= Self.aheadSeconds {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                let start = state.chunkStart
                let duration = state.chunkDuration
                let index = state.chunkIndex
                if let cached = await self?.cachedChunk(
                    index: index, generation: currentGeneration) {
                    await self?.scheduleChunk(
                        cached, index: index, duration: duration,
                        generation: currentGeneration)
                    continue
                }
                // Premix plus one stem per plugin-channel track
                // without an AU instrument, same window geometry
                // so every channel stays sample-aligned.
                let samples = renderSession.renderWindow(
                    start: start, duration: duration)
                var stems: [Int: [Float]] = [:]
                for trackIndex in renderSession.stemTracks {
                    stems[trackIndex] = renderSession
                        .renderStemWindow(trackIndex: trackIndex,
                                          start: start,
                                          duration: duration)
                }
                await self?.scheduleRendered(
                    samples: samples, stems: stems, index: index,
                    duration: duration,
                    generation: currentGeneration)
            }
        }
    }

    private struct ProducerState {
        var chunkIndex: Int
        var chunkStart: Double
        var chunkDuration: Double
        var ahead: Double
        var finished: Bool
        var loop: Bool
    }

    private func chunkStart(index: Int) -> Double {
        chunkBaseSeconds + (index == 0 ? 0
            : Self.firstChunkSeconds
                + Double(index - 1) * Self.chunkSeconds)
    }

    private func chunkDuration(index: Int, total: Double) -> Double {
        let nominal = index == 0 ? Self.firstChunkSeconds
            : Self.chunkSeconds
        return max(0, min(nominal, total - chunkStart(index: index)))
    }

    private func producerState(generation expected: Int)
        -> ProducerState? {
        guard generation == expected, let plan else { return nil }
        let total = plan.totalSeconds
        let start = chunkStart(index: nextChunkIndex)
        if start >= total - 0.001 {
            return ProducerState(chunkIndex: nextChunkIndex,
                                 chunkStart: start, chunkDuration: 0,
                                 ahead: 0, finished: true, loop: loop)
        }
        // Seconds of audio queued beyond the current playhead
        // (absolute across loop iterations, so a short loop does not
        // schedule unbounded iterations ahead).
        let elapsed = isPlaying || isPaused ? elapsedSeconds() : 0
        let ahead = scheduledAbsolute - elapsed
        return ProducerState(
            chunkIndex: nextChunkIndex,
            chunkStart: start,
            chunkDuration: chunkDuration(index: nextChunkIndex,
                                          total: total),
            ahead: ahead, finished: false, loop: loop)
    }

    private func wrapLoop(generation expected: Int) {
        guard generation == expected else { return }
        // After a mid-plan resume the first partial iteration ends
        // here; later iterations cover the whole loop from 0.
        chunkBaseSeconds = 0
        nextChunkIndex = 0
    }

    private func cachedChunk(index: Int, generation expected: Int)
        -> CachedChunk? {
        // Cache entries are whole-loop windows from plan start;
        // a mid-plan resume offset must render its partial windows.
        guard generation == expected, loop, chunkBaseSeconds == 0
        else { return nil }
        return chunkCache[index]
    }

    private func scheduleRendered(samples: [Float],
                                  stems: [Int: [Float]],
                                  index: Int, duration: Double,
                                  generation expected: Int) {
        guard generation == expected, let plan else { return }
        // A nil buffer must not return silently: nextChunkIndex
        // would never advance and the producer would re-render
        // this chunk in a busy loop. Fail the transport instead.
        // A missing stem buffer likewise stops playback rather
        // than drifting that channel out of alignment.
        guard let buffer = makeBuffer(samples: samples,
                                      sampleRate: plan.sampleRate)
        else {
            failPlayback("audio-buffer-allocation")
            return
        }
        var stemBuffers: [Int: AVAudioPCMBuffer] = [:]
        for (trackIndex, stemSamples) in stems {
            guard let stemBuffer = makeBuffer(
                samples: stemSamples, sampleRate: plan.sampleRate)
            else {
                failPlayback("audio-buffer-allocation")
                return
            }
            stemBuffers[trackIndex] = stemBuffer
        }
        let chunk = CachedChunk(premix: buffer, stems: stemBuffers)
        if loop, chunkBaseSeconds == 0 {
            cacheChunk(chunk, index: index)
        }
        scheduleChunk(chunk, index: index, duration: duration,
                      generation: expected)
    }

    private func cacheChunk(_ chunk: CachedChunk, index: Int) {
        if let old = chunkCache[index] {
            chunkCacheBytes -= old.bytes
            chunkCacheOrder.removeAll { $0 == index }
        }
        chunkCache[index] = chunk
        chunkCacheOrder.append(index)
        chunkCacheBytes += chunk.bytes
        // Evict least-recently-cached windows over the cap (the just
        // inserted window is kept even if it alone exceeds it).
        while chunkCacheBytes > Self.chunkCacheByteCap,
              chunkCacheOrder.count > 1 {
            let victim = chunkCacheOrder.removeFirst()
            if let evicted = chunkCache.removeValue(forKey: victim) {
                chunkCacheBytes -= evicted.bytes
            }
        }
    }

    private func clearChunkCache() {
        chunkCache = [:]
        chunkCacheOrder = []
        chunkCacheBytes = 0
    }

    private func scheduleChunk(_ chunk: CachedChunk, index: Int,
                               duration: Double,
                               generation expected: Int) {
        let buffer = chunk.premix
        guard generation == expected, let plan else { return }
        let isFirst = awaitingFirstChunk
        awaitingFirstChunk = false
        let isLast = !loop
            && chunkStart(index: index) + duration >= plan.totalSeconds - 0.001
        if isLast {
            finishedScheduling = true
            player.scheduleBuffer(
                buffer, at: nil, options: [],
                completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == expected,
                          self.isPlaying else { return }
                    self.finishPlayback()
                }
            }
        } else {
            player.scheduleBuffer(buffer, at: nil, options: [])
        }
        // Stem buffers queue on their channel's player node in
        // the same order/durations as the premix, so channels
        // cannot drift apart across chunks or loop wraps.
        for (trackIndex, stemBuffer) in chunk.stems {
            stemPlayers[trackIndex]?.scheduleBuffer(
                stemBuffer, at: nil, options: [])
        }
        scheduledAbsolute += duration
        nextChunkIndex = index + 1
        if isFirst {
            isRendering = false
            if let resumeElapsed = pendingResumeElapsed {
                // Plugin-rebuild resume: continue the snapshot
                // clock, so the rebuild gap does not count as
                // musical time and the playhead never jumps.
                pendingResumeElapsed = nil
                pausedElapsed = resumeElapsed
                if pendingResumePaused {
                    // Buffers queue on the stopped player node;
                    // resume() plays them from the snapshot.
                    pendingResumePaused = false
                    startedAt = nil
                    if isPlaying { isPlaying = false }
                    if !isPaused { isPaused = true }
                } else {
                    guard startEngineIfNeeded() else {
                        failPlayback(engineError
                            ?? "audio-engine-start")
                        return
                    }
                    startedAt = Date().addingTimeInterval(
                        0.06 - resumeElapsed)
                    clockBaseSeconds = resumeElapsed
                    playAllPlayers()
                    if !isPlaying { isPlaying = true }
                    if isPaused { isPaused = false }
                    startTimer()
                }
            } else {
                guard startEngineIfNeeded() else {
                    failPlayback(engineError
                        ?? "audio-engine-start")
                    return
                }
                startedAt = Date().addingTimeInterval(0.06)
                pausedElapsed = 0
                clockBaseSeconds = chunkBaseSeconds
                playAllPlayers()
                isPlaying = true
                isPaused = false
                startTimer()
            }
        }
    }

    /// Premix + every stem channel player together; they were
    /// scheduled with identical window geometry.
    private func playAllPlayers() {
        player.play()
        for stem in stemPlayers.values { stem.play() }
    }

    private func finishPlayback() {
        isPlaying = false
        isPaused = false
        timer?.invalidate()
        timer = nil
        producerTask?.cancel()
        producerTask = nil
        if let plan {
            currentQuarter = plan.quarter(
                atSeconds: plan.countInSeconds + plan.musicalSeconds)
            updateMeasure()
        }
        onFinished?()
    }

    func pause() {
        guard isPlaying else { return }
        if pendingResumeElapsed != nil {
            // Paused during a plugin-rebuild gap: the clock is
            // already frozen at the snapshot; just flip the resume
            // to land paused instead of playing.
            pendingResumePaused = true
            isPlaying = false
            isPaused = true
            return
        }
        pausedElapsed = elapsedSeconds()
        // Land the coarse position exactly where we paused, instead
        // of up to 1/15 s behind the (now frozen) cursor.
        if let plan {
            var elapsed = pausedElapsed
            if loop, plan.totalSeconds > 0 {
                elapsed = elapsed.truncatingRemainder(
                    dividingBy: plan.totalSeconds)
            }
            currentQuarter = plan.quarter(atSeconds: elapsed)
            updateMeasure()
        }
        player.pause()
        for stem in stemPlayers.values { stem.pause() }
        isPlaying = false
        isPaused = true
        timer?.invalidate()
        timer = nil
    }

    /// Instant resume: queued windows stay scheduled on the player
    /// node, so no re-render is needed when settings are unchanged.
    func resume() {
        guard session != nil, isPaused else { return }
        if pendingResumeElapsed != nil {
            // Resumed during a plugin-rebuild gap: flip the resume
            // to land playing; scheduleChunk starts the clock when
            // the first window lands.
            pendingResumePaused = false
            guard startEngineIfNeeded() else { return }
            isPlaying = true
            isPaused = false
            return
        }
        guard startEngineIfNeeded() else { return }
        playAllPlayers()
        startedAt = Date().addingTimeInterval(-pausedElapsed)
        isPlaying = true
        isPaused = false
        startTimer()
    }

    func stop() {
        stopInternal(resetPosition: true)
    }

    func seek(toQuarter quarter: Double) {
        currentQuarter = quarter
        updateMeasure()
    }

    /// Snap the coarse published position to the exact
    /// interpolated playhead. Live setting changes (speed,
    /// focus track, fixed tempo) restart rendering from
    /// `currentQuarter` in DocumentStore, which is up to
    /// 1/15 s stale; syncing first keeps a mid-playback
    /// speed change from audibly jumping backwards.
    func syncCoarsePositionForRestart() {
        guard isPlaying else { return }
        currentQuarter = interpolatedQuarter(at: Date())
        updateMeasure()
    }

    /// Short one-note preview through a dedicated player node.
    func preview(audio: RenderedAudio) {
        guard let buffer = makeBuffer(samples: audio.samples,
                                      sampleRate: audio.sampleRate)
        else {
            reportEngineFailure("audio-buffer-allocation",
                                notify: false)
            return
        }
        guard startEngineIfNeeded(reportFailure: false) else {
            return
        }
        previewPlayer.stop()
        previewPlayer.scheduleBuffer(buffer, at: nil, options: [])
        previewPlayer.play()
    }

    /// macOS output device selection for the playback engine.
    /// Changing the device on a running engine is unreliable
    /// (the set can be silently ignored or stop the engine), so
    /// the engine is stopped first, the device set and verified
    /// by read-back, then prepared and restarted if it was
    /// running. The selection is saved so graph rebuilds and
    /// later engine starts re-apply it.
    func setOutputDevice(_ deviceID: UInt32?) {
        #if os(macOS)
        selectedOutputDeviceID = deviceID
        cachedPresentationLatencyValue = nil
        let wasRunning = engine.isRunning
        if wasRunning { engine.stop() }
        // Verified here for immediate feedback; the restart
        // below re-applies and re-verifies before starting, so
        // its result is the one that decides playback.
        applySelectedOutputDevice(reportFailure: true)
        engine.prepare()
        guard wasRunning else { return }
        if startEngineIfNeeded() {
            if isPlaying, !isPaused { playAllPlayers() }
        } else if isPlaying, !isPaused {
            failPlayback(engineError ?? "audio-engine-start")
        }
        #endif
    }

    #if os(macOS)
    /// Apply the saved output device to the current engine and
    /// verify by reading the bound device back. No selection
    /// (system default) always succeeds. Failure is reported
    /// in engineError, never silent. Call only while the
    /// engine is stopped; setting a device on a running engine
    /// is the unreliable path this replaces.
    @discardableResult
    private func applySelectedOutputDevice(
        reportFailure: Bool) -> Bool {
        guard let deviceID = selectedOutputDeviceID else {
            return true
        }
        let status = AudioDeviceManager.setDevice(
            deviceID, on: engine.outputNode)
        let bound = AudioDeviceManager.currentDevice(
            on: engine.outputNode)
        guard status == noErr, bound == deviceID else {
            reportEngineFailure(
                "audio-output-device-bind-failed: "
                    + "status \(status) bound "
                    + "\(bound.map { String($0) } ?? "none") "
                    + "expected \(deviceID)",
                notify: reportFailure)
            return false
        }
        return true
    }

    /// AVAudioEngineConfigurationChange: the I/O device changed
    /// under the engine (system default switched, device
    /// unplugged, aggregate rebound). If the bound device
    /// drifted from the selection, stop, re-apply, prepare and
    /// restart; if it still matches but the change stopped the
    /// engine mid-playback, just restart. A change caused by
    /// our own setOutputDevice lands in the matching branch
    /// with the engine running, so it is a no-op, not a loop.
    private func handleEngineConfigurationChange() {
        // Device/route changed under us: the cached cursor
        // latency is stale even when the bound device still
        // matches the selection (system-default switch).
        cachedPresentationLatencyValue = nil
        let bound = AudioDeviceManager.currentDevice(
            on: engine.outputNode)
        if bound == selectedOutputDeviceID
            || selectedOutputDeviceID == nil {
            if engine.isRunning { refreshPresentationLatency() }
            if isPlaying, !isPaused, !engine.isRunning {
                if startEngineIfNeeded() {
                    playAllPlayers()
                } else {
                    failPlayback(engineError
                        ?? "audio-engine-start")
                }
            }
            return
        }
        let wasRunning = engine.isRunning
            || (isPlaying && !isPaused)
        if engine.isRunning { engine.stop() }
        applySelectedOutputDevice(reportFailure: true)
        engine.prepare()
        guard wasRunning else { return }
        if startEngineIfNeeded() {
            if isPlaying, !isPaused { playAllPlayers() }
        } else if isPlaying, !isPaused {
            failPlayback(engineError
                ?? "audio-output-device-bind-failed")
        }
    }
    #endif

    /// - Parameter keepTransportState: plugin graph rebuild only:
    ///   leave isPlaying/isPaused untouched so observers (follow
    ///   scroll) never see a spurious stop; the caller restores or
    ///   clears them synchronously in the same turn.
    /// - Parameter keepChunkCache: the cached loop windows are
    ///   pre-effect audio and stay valid across a graph rebuild
    ///   unless the render mute set changed.
    private func stopInternal(resetPosition: Bool,
                              keepTransportState: Bool = false,
                              keepChunkCache: Bool = false) {
        generation += 1
        producerTask?.cancel()
        producerTask = nil
        player.stop()
        for stem in stemPlayers.values { stem.stop() }
        previewPlayer.stop()
        if !keepTransportState {
            isPlaying = false
            isPaused = false
        }
        isRendering = false
        timer?.invalidate()
        timer = nil
        pausedElapsed = 0
        startedAt = nil
        iteration = 0
        lastIteration = 0
        session = nil
        plan = nil
        chunkBaseSeconds = 0
        nextChunkIndex = 0
        scheduledAbsolute = 0
        finishedScheduling = false
        awaitingFirstChunk = false
        pendingResumeElapsed = nil
        pendingResumePaused = false
        if !keepChunkCache { clearChunkCache() }
        if resetPosition {
            currentQuarter = 0
            currentMeasure = 0
        }
    }

    private func makeBuffer(samples: [Float],
                            sampleRate: Double) -> AVAudioPCMBuffer? {
        guard sampleRate.isFinite,
              (1_000...768_000).contains(sampleRate),
              samples.count >= 2,
              let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: 2)
        else { return nil }
        let frames = AVAudioFrameCount(samples.count / 2)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: frames),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = frames
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            for frame in 0..<Int(frames) {
                channels[0][frame] = base[frame * 2]
                channels[1][frame] = base[frame * 2 + 1]
            }
        }
        return buffer
    }

    /// Starts the engine, surfacing failure in `engineError`
    /// (and via `onEngineFailure` unless suppressed, e.g. warm-up
    /// and previews). Returns whether the engine is running.
    @discardableResult
    func startEngineIfNeeded(reportFailure: Bool = true) -> Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            // Don't downgrade a live-monitor session.
            if session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default)
            }
            try session.setActive(true)
        } catch {
            reportEngineFailure(
                "audio-session: \(error.localizedDescription)",
                notify: reportFailure)
            return false
        }
        #endif
        #if os(macOS)
        if !engine.isRunning,
           !applySelectedOutputDevice(
               reportFailure: reportFailure) {
            // Never start on the wrong device silently: the
            // bind failure is already in engineError.
            return false
        }
        #endif
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                reportEngineFailure(
                    "audio-engine-start: "
                        + error.localizedDescription,
                    notify: reportFailure)
                return false
            }
        }
        guard engine.isRunning else {
            reportEngineFailure("audio-engine-not-running",
                                notify: reportFailure)
            return false
        }
        // Query the output latency once for this engine/device
        // configuration; the 60 fps cursor reads the cache.
        if cachedPresentationLatencyValue == nil {
            refreshPresentationLatency()
        }
        if engineError != nil { engineError = nil }
        return true
    }

    private func reportEngineFailure(_ message: String,
                                     notify: Bool) {
        if engineError != message { engineError = message }
        if notify { onEngineFailure?(message) }
    }

    /// Stops the transport on an audio failure: never leave the
    /// UI showing "playing" over silence.
    private func failPlayback(_ message: String) {
        reportEngineFailure(message, notify: true)
        stopInternal(resetPosition: false)
        onFinished?()
    }

    private func elapsedSeconds() -> Double {
        guard let startedAt else { return pausedElapsed }
        if isPaused { return pausedElapsed }
        return sampleElapsedSeconds()
            ?? Date().timeIntervalSince(startedAt)
    }

    private func startTimer() {
        timer?.invalidate()
        lastCoarsePublish = .distantPast
        // Internal tick stays 30 Hz (feedback judging + loop wrap),
        // but only every other tick publishes to SwiftUI (~15 Hz);
        // the 60 fps cursor interpolates on its own layer and the
        // meters/LCD do not need more than 15 Hz.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        timer.tolerance = 1.0 / 120.0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard isPlaying, let plan else { return }
        guard engine.isRunning else {
            failPlayback("audio-engine-stopped")
            return
        }
        var elapsed = elapsedSeconds()
        if loop, plan.totalSeconds > 0 {
            let period = plan.totalSeconds
            let currentIteration = Int(elapsed / period)
            if currentIteration != lastIteration {
                lastIteration = currentIteration
                iteration = currentIteration
                onLoopIteration?(currentIteration)
            }
            elapsed = elapsed.truncatingRemainder(dividingBy: period)
        }
        // Buffering indicator only if the producer ever falls behind.
        // Assign only on change: every @Published assignment, even of
        // an equal value, invalidates observing views.
        let buffering = !finishedScheduling && !loop
            && scheduledAbsolute < elapsed + 0.25
        if buffering != isRendering { isRendering = buffering }
        let quarter = plan.quarter(atSeconds: elapsed)
        onPlayheadTick?(quarter)
        // Coarse publish at ~15 Hz (or immediately on measure change
        // so auto-scroll / LCD bar number never lag a bar behind).
        let now = Date()
        let measure = measureIndex(forQuarter: quarter)
        if now.timeIntervalSince(lastCoarsePublish) >= 1.0 / 15.0
            || measure != currentMeasure {
            lastCoarsePublish = now
            currentQuarter = quarter
            if measure != currentMeasure { currentMeasure = measure }
        }
    }

    /// Binary search over measure starts (was a linear scan per tick).
    private func measureIndex(forQuarter quarter: Double) -> Int {
        var low = 0
        var high = measureStarts.count - 1
        var result = 0
        while low <= high {
            let mid = (low + high) / 2
            if measureStarts[mid] <= quarter {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }

    private func updateMeasure() {
        let measure = measureIndex(forQuarter: currentQuarter)
        if measure != currentMeasure { currentMeasure = measure }
    }
}
