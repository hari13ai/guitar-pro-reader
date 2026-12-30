import Foundation
import AVFoundation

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

    /// Continuous musical position at `date`, interpolated from the
    /// audio clock (startedAt + plan tempo map, loop-wrapped). Pure
    /// read: publishes nothing, so a 60 fps cursor layer can call it
    /// every frame. Falls back to the coarse published value when
    /// paused / stopped / not yet started.
    func interpolatedQuarter(at date: Date) -> Double {
        guard isPlaying, let plan, let startedAt else {
            return currentQuarter
        }
        // Cursor follows the sound actually heard: subtract the
        // output device latency (alphaTab does the same), so the
        // playhead does not run ahead of the audio on sound cards.
        var elapsed = date.timeIntervalSince(startedAt)
            - engine.outputNode.presentationLatency
        if loop, plan.totalSeconds > 0 {
            elapsed = elapsed.truncatingRemainder(
                dividingBy: plan.totalSeconds)
        }
        return plan.quarter(atSeconds: max(0, elapsed))
    }

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var previewPlayer = AVAudioPlayerNode()
    private var session: RenderSession?
    private var plan: RenderPlan?
    private var measureStarts: [Double] = []
    private var loop = false
    private var startedAt: Date?
    private var pausedElapsed: Double = 0
    private var timer: Timer?
    private var generation = 0
    private var lastIteration = 0

    // Streaming producer state (main-actor confined; rendering itself
    // happens on a detached task).
    private var producerTask: Task<Void, Never>?
    private var nextChunkIndex = 0
    /// Total seconds queued on the player node across loop iterations.
    private var scheduledAbsolute: Double = 0
    private var finishedScheduling = false
    /// Loop windows are cached so iterations after the first are free,
    /// byte-capped: a whole 4-minute song of stereo Float buffers is
    /// ~85 MB, which must not stay resident just because loop is on.
    private var chunkCache: [Int: AVAudioPCMBuffer] = [:]
    private var chunkCacheOrder: [Int] = []
    private var chunkCacheBytes = 0
    private static let chunkCacheByteCap = 64 * 1024 * 1024
    /// Last coarse-publish time (15 Hz throttle for @Published).
    private var lastCoarsePublish = Date.distantPast

    /// Accompaniment volume, applied live on the player node. The render
    /// master gain already includes compensation; this multiplies it
    /// (audit B5: the slider must not be overwritten on play).
    var accompanimentVolume: Float = 0.85 {
        didSet { player.volume = accompanimentVolume }
    }

    private static let firstChunkSeconds = 1.0
    private static let chunkSeconds = 4.0
    private nonisolated static let aheadSeconds = 12.0

    init() {
        buildGraph()
    }

    /// Hosted Audio Units (PluginHost): master effect chain after
    /// the player, AU instruments straight into the main mixer.
    /// Units are re-attached on every graph rebuild; they must be
    /// detached from the old engine first (a node belongs to one
    /// engine at a time).
    private var pluginEffectUnits: [AVAudioUnit] = []
    private var pluginInstrumentUnits: [AVAudioUnit] = []
    /// PDC delay lines (PluginHost): one after the master chain on
    /// the render path, one after each AU instrument. Always in
    /// the graph (delayTime 0 = transparent) so compensation
    /// changes retime live instead of rebuilding/stopping playback.
    private var renderCompensation: Double = 0
    private var instrumentCompensations: [Double] = []
    private var renderDelayNode: AVAudioUnitDelay?
    private var instrumentDelayNodes: [AVAudioUnitDelay] = []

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

    func setPluginUnits(effects: [AVAudioUnit],
                        instruments: [AVAudioUnit],
                        renderCompensation: Double = 0,
                        instrumentCompensations: [Double] = []) {
        if effects == pluginEffectUnits,
           instruments == pluginInstrumentUnits {
            // Compensation-only change (latency/bypass/PDC toggle):
            // retime the delay lines in place, playback continues.
            self.renderCompensation = renderCompensation
            self.instrumentCompensations = instrumentCompensations
            renderDelayNode?.delayTime =
                min(max(0, renderCompensation), 2)
            for (node, seconds) in zip(instrumentDelayNodes,
                                       instrumentCompensations) {
                node.delayTime = min(max(0, seconds), 2)
            }
            return
        }
        stopInternal(resetPosition: false)
        detachPluginUnits()
        pluginEffectUnits = effects
        pluginInstrumentUnits = instruments
        self.renderCompensation = renderCompensation
        self.instrumentCompensations = instrumentCompensations
        if engine.isRunning { engine.stop() }
        buildGraph()
    }

    private func detachPluginUnits() {
        for unit in pluginEffectUnits + pluginInstrumentUnits
        where unit.engine === engine {
            engine.detach(unit)
        }
        if let renderDelayNode, renderDelayNode.engine === engine {
            engine.detach(renderDelayNode)
        }
        for node in instrumentDelayNodes where node.engine === engine {
            engine.detach(node)
        }
        renderDelayNode = nil
        instrumentDelayNodes = []
    }

    private func buildGraph() {
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        previewPlayer = AVAudioPlayerNode()
        engine.attach(player)
        engine.attach(previewPlayer)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100,
                                   channels: 2)
        // player -> [AU master effects...] -> main mixer. AU
        // connections use a nil format so each unit negotiates its
        // own channel layout; the engine inserts converters.
        var chainTail: AVAudioNode = player
        for unit in pluginEffectUnits {
            engine.attach(unit)
            engine.connect(chainTail, to: unit,
                           format: chainTail === player ? format : nil)
            chainTail = unit
        }
        // PDC delay line on the render path, after the master
        // chain, aligning the mix with the AU-instrument tracks.
        let renderDelay = Self.makeDelayNode(
            seconds: renderCompensation)
        engine.attach(renderDelay)
        engine.connect(chainTail, to: renderDelay,
                       format: chainTail === player ? format : nil)
        engine.connect(renderDelay, to: engine.mainMixerNode,
                       format: nil)
        renderDelayNode = renderDelay
        engine.connect(previewPlayer, to: engine.mainMixerNode,
                       format: format)
        instrumentDelayNodes = []
        for (index, unit) in pluginInstrumentUnits.enumerated() {
            engine.attach(unit)
            let delay = Self.makeDelayNode(
                seconds: index < instrumentCompensations.count
                    ? instrumentCompensations[index] : 0)
            engine.attach(delay)
            engine.connect(unit, to: delay, format: nil)
            engine.connect(delay, to: engine.mainMixerNode,
                           format: nil)
            instrumentDelayNodes.append(delay)
        }
        player.volume = accompanimentVolume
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
        startEngineIfNeeded()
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
        nextChunkIndex = 0
        scheduledAbsolute = 0
        finishedScheduling = false
        clearChunkCache()
        startEngineIfNeeded()
        player.volume = accompanimentVolume

        // Producer: render windows ahead of the playhead, schedule
        // them gaplessly on the player node. The first 1 s window is
        // rendered at user-initiated priority and starts playback as
        // soon as it lands; the rest stream in behind it.
        producerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let state = await self.producerState(
                    generation: currentGeneration)
                guard let state else { return }
                if state.finished {
                    if state.loop {
                        await self.wrapLoop(generation: currentGeneration)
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
                if let cached = await self.cachedChunk(
                    index: index, generation: currentGeneration) {
                    await self.scheduleChunk(cached, index: index,
                                             duration: duration,
                                             generation: currentGeneration)
                    continue
                }
                let samples = renderSession.renderWindow(
                    start: start, duration: duration)
                await self.scheduleRendered(samples: samples,
                                            index: index,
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
        index == 0 ? 0
            : Self.firstChunkSeconds
                + Double(index - 1) * Self.chunkSeconds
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
        nextChunkIndex = 0
    }

    private func cachedChunk(index: Int, generation expected: Int)
        -> AVAudioPCMBuffer? {
        guard generation == expected, loop else { return nil }
        return chunkCache[index]
    }

    private func scheduleRendered(samples: [Float], index: Int,
                                  duration: Double,
                                  generation expected: Int) {
        guard generation == expected, let plan else { return }
        guard let buffer = makeBuffer(samples: samples,
                                      sampleRate: plan.sampleRate)
        else { return }
        if loop { cacheChunk(buffer, index: index) }
        scheduleChunk(buffer, index: index, duration: duration,
                      generation: expected)
    }

    private func cacheChunk(_ buffer: AVAudioPCMBuffer, index: Int) {
        let bytes = Int(buffer.frameLength)
            * Int(buffer.format.channelCount) * MemoryLayout<Float>.size
        if let old = chunkCache[index] {
            chunkCacheBytes -= Int(old.frameLength)
                * Int(old.format.channelCount)
                * MemoryLayout<Float>.size
            chunkCacheOrder.removeAll { $0 == index }
        }
        chunkCache[index] = buffer
        chunkCacheOrder.append(index)
        chunkCacheBytes += bytes
        // Evict least-recently-cached windows over the cap (the just
        // inserted window is kept even if it alone exceeds it).
        while chunkCacheBytes > Self.chunkCacheByteCap,
              chunkCacheOrder.count > 1 {
            let victim = chunkCacheOrder.removeFirst()
            if let evicted = chunkCache.removeValue(forKey: victim) {
                chunkCacheBytes -= Int(evicted.frameLength)
                    * Int(evicted.format.channelCount)
                    * MemoryLayout<Float>.size
            }
        }
    }

    private func clearChunkCache() {
        chunkCache = [:]
        chunkCacheOrder = []
        chunkCacheBytes = 0
    }

    private func scheduleChunk(_ buffer: AVAudioPCMBuffer, index: Int,
                               duration: Double,
                               generation expected: Int) {
        guard generation == expected, let plan else { return }
        let isFirst = startedAt == nil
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
        scheduledAbsolute += duration
        nextChunkIndex = index + 1
        if isFirst {
            isRendering = false
            startedAt = Date().addingTimeInterval(0.06)
            pausedElapsed = 0
            player.play()
            isPlaying = true
            isPaused = false
            startTimer()
        }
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
        isPlaying = false
        isPaused = true
        timer?.invalidate()
        timer = nil
    }

    /// Instant resume: queued windows stay scheduled on the player
    /// node, so no re-render is needed when settings are unchanged.
    func resume() {
        guard session != nil, isPaused else { return }
        startEngineIfNeeded()
        player.play()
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

    /// Short one-note preview through a dedicated player node.
    func preview(audio: RenderedAudio) {
        guard let buffer = makeBuffer(samples: audio.samples,
                                      sampleRate: audio.sampleRate)
        else { return }
        startEngineIfNeeded()
        previewPlayer.stop()
        previewPlayer.scheduleBuffer(buffer, at: nil, options: [])
        previewPlayer.play()
    }

    /// macOS output device selection for the playback engine.
    func setOutputDevice(_ deviceID: UInt32?) {
        #if os(macOS)
        let wasRunning = engine.isRunning
        AudioDeviceManager.setDevice(deviceID, on: engine.outputNode)
        // Changing the output device can stop the engine; bring it
        // back so playback sound continues on the new device.
        if wasRunning, !engine.isRunning {
            try? engine.start()
            if isPlaying, !isPaused { player.play() }
        }
        #endif
    }

    private func stopInternal(resetPosition: Bool) {
        generation += 1
        producerTask?.cancel()
        producerTask = nil
        player.stop()
        previewPlayer.stop()
        isPlaying = false
        isPaused = false
        isRendering = false
        timer?.invalidate()
        timer = nil
        pausedElapsed = 0
        startedAt = nil
        iteration = 0
        lastIteration = 0
        session = nil
        plan = nil
        nextChunkIndex = 0
        scheduledAbsolute = 0
        finishedScheduling = false
        clearChunkCache()
        if resetPosition {
            currentQuarter = 0
            currentMeasure = 0
        }
    }

    private func makeBuffer(samples: [Float],
                            sampleRate: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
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

    func startEngineIfNeeded() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // Don't downgrade a live-monitor session.
        if session.category != .playAndRecord {
            try? session.setCategory(.playback, mode: .default)
        }
        try? session.setActive(true)
        #endif
        if !engine.isRunning {
            try? engine.start()
        }
    }

    private func elapsedSeconds() -> Double {
        guard let startedAt else { return pausedElapsed }
        if isPaused { return pausedElapsed }
        return Date().timeIntervalSince(startedAt)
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
