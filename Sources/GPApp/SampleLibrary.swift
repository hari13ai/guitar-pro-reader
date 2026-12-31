import Foundation
import AVFoundation
#if os(iOS)
import UIKit
#endif

// MARK: - Bundled samples + GP soundbank library
//
// Bundled: Resources/Samples/<kind>/<root>_<layer>.flac (951 FLAC v2,
// 16-bit/44.1 kHz stereo, same open sample pack as the web version),
// driven by Resources/Samples/mapping.json (kind -> root/layer/file;
// drums keyed by GM drum pitch). Decoded once with AVAudioFile and
// cached as mono PCM. FLAC decoding is built into Core Audio since
// macOS 10.13 / iOS 11, so the macOS 13 / iOS 16 targets need no
// transcoding; a decode failure returns nil and the renderer falls
// back to synthesis for that note.
// GP bank: user-selected folder scanned for .gp7bank + set JSON files.
// Wave data (Ogg Vorbis) is read by offset and decoded with the vendored
// stb_vorbis (Apple platforms have no native Vorbis decoder). The folder
// is remembered with a security-scoped bookmark; samples are never
// copied or uploaded.

final class SampleLibrary: NoteSampleProvider, @unchecked Sendable {
    private let lock = NSLock()
    // Decoded-sample caches, byte-capped LRU. The 951 bundled FLACs
    // are 128 MB compressed but ~655 MiB decoded as mono Float
    // (~0.69 MiB/sample average), so caps are in decoded bytes and
    // hits refresh recency (true LRU, not FIFO). Tiered like a DAW
    // sampler's preload pool (alphaTab likewise only materializes
    // the voices a score actually triggers): the bundled set is
    // the primary working set, the GP bank is an alternative source
    // for the same tracks, so it gets the smaller tier and the two
    // are rarely both full. 96 + 32 = 128 MiB here; with the synth
    // voice cache (24 MiB) and loop chunk cache (32 MiB) the app's
    // total cache ceiling is 184 MiB, down from 384 MiB. A sample
    // evicted under pressure simply decodes again on its next note
    // (the render producer runs ~12 s ahead of the playhead, so a
    // re-decode never reaches the audible edge).
    private var bundledCache: [String: SampleBuffer] = [:]
    private var bundledCacheOrder: [String] = [] // LRU -> MRU
    private var bundledCacheBytes = 0
    private static let bundledByteCap = 96 * 1024 * 1024
    private var bundledMapping: [String: [BundledEntry]]?
    private var bundledMappingLoaded = false
    private var bankWaveCache: [String: SampleBuffer] = [:]
    private var bankCacheOrder: [String] = [] // LRU -> MRU
    private var bankCacheBytes = 0
    private static let bankByteCap = 32 * 1024 * 1024

    private static func byteCount(_ buffer: SampleBuffer) -> Int {
        buffer.samples.count * MemoryLayout<Float>.size
    }

    /// Inserts/refreshes one entry and evicts least-recently-used
    /// entries until under `cap`. Caller must hold `lock`. The entry
    /// just inserted is never evicted, even if it alone exceeds the
    /// cap (a single very long sample must still play).
    private func storeInCache(_ buffer: SampleBuffer, key: String,
                              cache: inout [String: SampleBuffer],
                              order: inout [String],
                              bytes: inout Int, cap: Int) {
        if let old = cache[key] {
            bytes -= Self.byteCount(old)
            order.removeAll { $0 == key }
        }
        cache[key] = buffer
        order.append(key)
        bytes += Self.byteCount(buffer)
        while bytes > cap, order.count > 1 {
            let victim = order.removeFirst()
            if let evicted = cache.removeValue(forKey: victim) {
                bytes -= Self.byteCount(evicted)
            }
        }
    }

    /// Marks a cache hit as most-recently-used. Caller holds `lock`.
    private func touchCache(key: String, order: inout [String]) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
    }

    /// Resident decoded bytes, for diagnostics / memory reports.
    var cachedSampleBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return bundledCacheBytes + bankCacheBytes
    }

    /// Evicts least-recently-used decoded samples until the total
    /// resident bytes fit `budget`. Called on song change (release
    /// the previous song's working set, keep a warm core for shared
    /// instruments) and on memory-pressure warnings.
    func trimCaches(toTotalBytes budget: Int) {
        lock.lock()
        while bundledCacheBytes + bankCacheBytes > budget {
            // Evict from whichever cache holds the older tail; order
            // arrays are LRU-first, and the bundled cache is the
            // larger resident in practice, so drain it first.
            if bundledCacheOrder.count > 1,
               let victim = bundledCacheOrder.first,
               let evicted = bundledCache.removeValue(forKey: victim) {
                bundledCacheOrder.removeFirst()
                bundledCacheBytes -= Self.byteCount(evicted)
            } else if bankCacheOrder.count > 1,
                      let victim = bankCacheOrder.first,
                      let evicted = bankWaveCache.removeValue(
                        forKey: victim) {
                bankCacheOrder.removeFirst()
                bankCacheBytes -= Self.byteCount(evicted)
            } else {
                break
            }
        }
        lock.unlock()
    }

    /// Drops all decoded samples (e.g. under memory pressure); the
    /// next note simply decodes again from disk.
    func purgeCaches() {
        lock.lock()
        bundledCache = [:]; bundledCacheOrder = []
        bundledCacheBytes = 0
        bankWaveCache = [:]; bankCacheOrder = []
        bankCacheBytes = 0
        lock.unlock()
    }

    // GP library state (mutated on main, read during render under lock).
    private(set) var banks: [String: GPBank] = [:]
    private(set) var sets: [String: GPInstrumentSet] = [:]
    private(set) var libraryFolderName: String?

    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init() {
        // Respond to system memory pressure instead of being killed
        // for the decoded-sample cache: warning trims to a small
        // working set, critical purges everything (samples simply
        // decode again on the next note). This is the NSCache-style
        // contract, with our byte-capped LRU as the cache.
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            if source.data.contains(.critical) {
                self.purgeCaches()
            } else {
                self.trimCaches(toTotalBytes: 32 * 1024 * 1024)
            }
        }
        source.resume()
        memoryPressureSource = source
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.purgeCaches()
        }
        #endif
    }

    /// Lock-protected snapshot for UI reads (banks/sets are written
    /// on a background queue during loadLibrary).
    var librarySummary: (folder: String?, banks: Int, sets: Int) {
        lock.lock(); defer { lock.unlock() }
        return (libraryFolderName, banks.count, sets.count)
    }

    var isBankLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !banks.isEmpty
    }

    var sortedSets: [GPInstrumentSet] {
        lock.lock()
        defer { lock.unlock() }
        return sets.values.sorted {
            ($0.instrumentSet + $0.name) < ($1.instrumentSet + $1.name)
        }
    }

    // MARK: NoteSampleProvider

    func sample(trackIndex: Int, tone: ToneSettings, pitch: Int,
                note: Note, isPercussion: Bool) -> SampleBuffer? {
        if isPercussion {
            // Real drum samples (MuldjordKit) in bundled and GP-bank
            // modes alike; pure-synth mode keeps the synth kit.
            guard tone.source != .synth else { return nil }
            return bundledSample(kindName: "drums", pitch: pitch,
                                 velocity: note.velocity,
                                 isPercussion: true)
        }
        switch tone.source {
        case .synth:
            return nil
        case .bundled:
            return bundledSample(kindName: tone.kind.rawValue, pitch: pitch,
                                 velocity: note.velocity,
                                 isPercussion: false)
        case .gpBank(let setId):
            return bankSample(setId: setId, tone: tone, pitch: pitch,
                              note: note)
                ?? bundledSample(kindName: tone.kind.rawValue, pitch: pitch,
                                 velocity: note.velocity,
                                 isPercussion: false)
        }
    }

    // MARK: Bundled FLAC samples (mapping.json driven)

    private struct BundledEntry: Decodable, Sendable {
        var root: Int
        var layer: Int
        var file: String
        var gainDb: Double?
    }

    private struct BundledInstrument: Decodable {
        var samples: [BundledEntry]
    }

    private struct BundledMappingFile: Decodable {
        var instruments: [String: BundledInstrument]
    }

    /// Parses mapping.json once; nil when missing/unreadable (renderer
    /// then falls back to synthesis instead of failing playback).
    private func loadBundledMapping() -> [String: [BundledEntry]]? {
        lock.lock()
        defer { lock.unlock() }
        if bundledMappingLoaded { return bundledMapping }
        bundledMappingLoaded = true
        guard let url = Bundle.main.url(forResource: "mapping",
                                        withExtension: "json",
                                        subdirectory: "Samples")
            ?? Bundle.main.url(forResource: "mapping",
                               withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(
                BundledMappingFile.self, from: data)
        else { return nil }
        bundledMapping = decoded.instruments.mapValues {
            $0.samples.sorted { ($0.root, $0.layer) < ($1.root, $1.layer) }
        }
        return bundledMapping
    }

    private func bundledSample(kindName: String, pitch: Int, velocity: Int,
                               isPercussion: Bool) -> SampleBuffer? {
        guard let entries = loadBundledMapping()?[kindName],
              !entries.isEmpty else { return nil }
        // Nearest root (web version: every 3 semitones, max shift 1.5).
        // Drums must match exactly: a neighbouring root is a
        // different drum (crash must never play the ride sample);
        // an unmatched drum falls back to the synth kit, which
        // voices every GM pitch.
        // Allocation-free scan: entries are sorted by (root,
        // layer) at load, and this runs per rendered note on
        // parallel render threads -- it used to build a Set,
        // sort roots and layers, and filter on every note.
        // Ties keep the lower root, as the old sorted-min did.
        var root = entries[0].root
        var rootDistance = abs(root - pitch)
        var previousRoot = root
        for candidate in entries where candidate.root != previousRoot {
            previousRoot = candidate.root
            let distance = abs(candidate.root - pitch)
            if distance < rootDistance {
                root = candidate.root
                rootDistance = distance
            }
        }
        if isPercussion, root != pitch { return nil }
        // Beyond +-6 semitones a shifted sample stops sounding like
        // the instrument (Shine On had +15/-12); fall back to the
        // same-kind synth voice at the correct pitch instead.
        if !isPercussion, abs(root - pitch) > 6 { return nil }
        // Velocity layer across however many layers this root has
        // (2-4 in the upgraded library): velocity 1...127 maps
        // evenly onto the layer range. The root's entries are
        // contiguous and layer-sorted.
        var firstForRoot: BundledEntry?
        var layerCount = 0
        for candidate in entries where candidate.root == root {
            if firstForRoot == nil { firstForRoot = candidate }
            layerCount += 1
        }
        guard let firstForRoot else { return nil }
        let wantedIndex: Int
        if layerCount <= 1 {
            wantedIndex = 0
        } else {
            let fraction = Double(max(1, min(127, velocity)) - 1) / 126
            wantedIndex = min(layerCount - 1,
                              Int(fraction * Double(layerCount)))
        }
        var wantedLayer = firstForRoot.layer
        var seenForRoot = 0
        for candidate in entries where candidate.root == root {
            if seenForRoot == wantedIndex {
                wantedLayer = candidate.layer
                break
            }
            seenForRoot += 1
        }
        let entry = entries.first {
            $0.root == root && $0.layer == wantedLayer
        } ?? firstForRoot
        // Drums play at native pitch (web playbackRate = 1).
        // Choir/pad samples measure ~20 cents flat, so the
        // declared root sits 0.2 semitone BELOW the nominal
        // root: playback rate pitch/root then rises by 20 cents
        // to compensate. (The old +0.2 pushed them a further
        // 20 cents flat, ~40 cents total.)
        let centsOffset = (kindName == "choir" || kindName == "pad")
            ? -0.2 : 0
        let rootPitch = isPercussion ? Double(pitch)
            : Double(root) + centsOffset

        lock.lock()
        if let cached = bundledCache[entry.file] {
            touchCache(key: entry.file, order: &bundledCacheOrder)
            lock.unlock()
            return SampleBuffer(samples: cached.samples,
                                sampleRate: cached.sampleRate,
                                rootPitch: rootPitch,
                                gainDb: entry.gainDb ?? 0,
                                peak: cached.peak)
        }
        lock.unlock()

        let relative = entry.file as NSString
        let name = (relative.deletingPathExtension as NSString)
            .lastPathComponent
        let folder = relative.deletingLastPathComponent
        let ext = relative.pathExtension.isEmpty
            ? "flac" : relative.pathExtension
        let subdirectory = folder.isEmpty ? "Samples" : "Samples/\(folder)"
        guard let url = Bundle.main.url(forResource: name, withExtension: ext,
                                        subdirectory: subdirectory)
            ?? Bundle.main.url(forResource: name, withExtension: ext)
        else { return nil }
        guard let decoded = Self.decodeAudioFile(url: url) else { return nil }
        let buffer = SampleBuffer(samples: decoded.samples,
                                  sampleRate: decoded.sampleRate,
                                  rootPitch: rootPitch,
                                  gainDb: entry.gainDb ?? 0)
        lock.lock()
        storeInCache(buffer, key: entry.file, cache: &bundledCache,
                     order: &bundledCacheOrder,
                     bytes: &bundledCacheBytes,
                     cap: Self.bundledByteCap)
        lock.unlock()
        return buffer
    }

    static func decodeAudioFile(url: URL)
        -> (samples: [Float], sampleRate: Double)? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: frames),
              (try? file.read(into: buffer)) != nil,
              let channels = buffer.floatChannelData else { return nil }
        let channelCount = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: Int(buffer.frameLength))
        for frame in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for channel in 0..<channelCount {
                sum += channels[channel][frame]
            }
            mono[frame] = sum / Float(max(1, channelCount))
        }
        return (mono, format.sampleRate)
    }

    // MARK: Preload (decode ahead of the first play press)

    /// Decodes, in parallel on a background queue, the samples the
    /// opening window of this score needs (kinds/sources and pitches
    /// actually used), so pressing play never waits on FLAC/Ogg
    /// decoding. Windowed, not whole-score: decoding every distinct
    /// sample of a long multi-track score up front both spiked
    /// memory and thrashed the byte-capped LRU (early samples were
    /// evicted by later ones before play was ever pressed). Later
    /// samples decode on demand inside the render producer, which
    /// runs ~12 s ahead of the playhead. 64 quarters is ~32 s at
    /// 120 BPM -- comfortably past the producer's lookahead plus
    /// the first chunk -- and the job cap bounds the decode burst
    /// on dense openings. Safe to call repeatedly; already-cached
    /// samples are skipped by sample().
    func preload(score: Score, tones: [Int: ToneSettings],
                 transpose: Int, capoSimulation: Int,
                 startingMeasure: Int = 0,
                 windowQuarters: Double = 64) {
        struct Job: Sendable {
            var trackIndex: Int
            var tone: ToneSettings
            var pitch: Int
            var note: Note
            var isPercussion: Bool
        }
        var seen = Set<String>()
        var jobs: [Job] = []
        let measureStarts = score.measureStartQuarters()
        let windowStartQuarter = measureStarts[safe: startingMeasure]
            ?? 0
        let windowEndQuarter = windowStartQuarter
            + max(0, windowQuarters)
        // ~160 average samples is already past the bundled tier;
        // more jobs would only evict each other before first play.
        let maxJobs = 160
        for (trackIndex, track) in score.tracks.enumerated() {
            if jobs.count >= maxJobs { break }
            let tone = tones[trackIndex]
                ?? ToneSettings.default(for: track)
            if tone.source == .synth && !track.isPercussion { continue }
            let offset = track.isPercussion ? 0
                : transpose
                    + (track.fretted ? capoSimulation : 0)
            // Preload the tones program changes switch to as well
            // (measure granularity is enough for decoding ahead), so
            // playback does not wait on a decode at the switch. Only
            // when the track still uses its identified default kind:
            // a user-chosen tone disables change-following in Synth.
            let followsChanges = !track.isPercussion
                && !track.programChanges.isEmpty
                && tone.kind == ToneSettings.default(for: track).kind
            for (measureIndex, measure) in track.measures.enumerated() {
                // Window bound: measures before the window are
                // skipped, the first measure past it ends the scan
                // (measure starts are monotonic), so job collection
                // no longer walks the whole score on the caller's
                // thread either.
                let measureStart = measureStarts[safe: measureIndex]
                    ?? Double(measureIndex * 4)
                if measureStart + measure.quarterNotes
                    <= windowStartQuarter { continue }
                if measureStart >= windowEndQuarter { break }
                if jobs.count >= maxJobs { break }
                var measureTone = tone
                if followsChanges {
                    for change in track.programChanges
                    where change.measure <= measureIndex {
                        measureTone = ToneSettings.preset(
                            kind: ToneSettings.kind(
                                for: track, program: change.program))
                    }
                }
                for voice in measure.voices {
                    for beat in voice {
                        for note in beat.notes {
                            guard let base = track.soundingPitch(
                                for: note) else { continue }
                            let pitch = base + offset
                            let layer = note.velocity >= 96 ? 3
                                : note.velocity >= 72 ? 2
                                : note.velocity >= 48 ? 1 : 0
                            // Dedupe by the sample that will
                            // actually be decoded (source + kind +
                            // pitch + layer), not by track/string:
                            // the same sample on five tracks used
                            // to decode five times concurrently.
                            let key = "\(measureTone.source)"
                                + "|\(measureTone.kind.rawValue)"
                                + "|\(pitch)|\(layer)"
                            if jobs.count < maxJobs,
                               seen.insert(key).inserted {
                                jobs.append(Job(trackIndex: trackIndex,
                                                tone: measureTone,
                                                pitch: pitch,
                                                note: note,
                                                isPercussion:
                                                    track.isPercussion))
                            }
                        }
                    }
                }
            }
        }
        guard !jobs.isEmpty else { return }
        let library = self
        DispatchQueue.global(qos: .userInitiated).async {
            // Bounded decode concurrency: unbounded concurrentPerform
            // spiked CPU/memory (every core decoding FLAC at once)
            // and starved the UI on smaller machines.
            let gate = DispatchSemaphore(value: 4)
            DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                gate.wait()
                let job = jobs[i]
                _ = library.sample(trackIndex: job.trackIndex,
                                   tone: job.tone, pitch: job.pitch,
                                   note: job.note,
                                   isPercussion: job.isPercussion)
                gate.signal()
            }
        }
    }

    // MARK: GP soundbank

    struct LoadResult: Sendable {
        var bankCount: Int
        var setCount: Int
        var failures: [String]
    }

    /// Scans a folder recursively for .gp7bank and set JSON files.
    /// Caller must hold security-scoped access to `folder`.
    func loadLibrary(folder: URL) -> LoadResult {
        var bankFiles: [URL] = []
        var setFiles: [URL] = []
        let keys: [URLResourceKey] = [.isRegularFileKey]
        if let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                let ext = url.pathExtension.lowercased()
                if ext == "gp7bank" {
                    bankFiles.append(url)
                } else if ext == "json" {
                    setFiles.append(url)
                }
            }
        }
        var newBanks: [String: GPBank] = [:]
        var failures: [String] = []
        for url in bankFiles {
            do {
                let bank = try GPBankLoader.loadBank(url: url)
                newBanks[bank.id] = bank
            } catch {
                failures.append(url.lastPathComponent)
            }
        }
        var newSets: [String: GPInstrumentSet] = [:]
        for url in setFiles {
            if let set = GPBankLoader.loadSet(url: url) {
                newSets[set.id] = set
            }
        }
        lock.lock()
        banks = newBanks
        sets = newSets
        bankWaveCache = [:]
        bankCacheOrder = []
        bankCacheBytes = 0
        libraryFolderName = folder.lastPathComponent
        lock.unlock()
        return LoadResult(bankCount: newBanks.count,
                          setCount: newSets.count, failures: failures)
    }

    func bank(forSetId setId: String) -> GPBank? {
        lock.lock()
        defer { lock.unlock() }
        let bankId = sets[setId]?.bankId ?? setId
        return banks[bankId]
    }

    /// Auto-assigns an instrument set for a track kind, or nil.
    func autoAssignSetId(kind: ToneKind, trackName: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !banks.isEmpty else { return nil }
        let lowerName = trackName.lowercased()
        for set in sets.values where !set.name.isEmpty {
            if lowerName.contains(set.name.lowercased()) {
                return set.id
            }
        }
        for candidate in GPBankLoader.preferredSetIds(kind: kind) {
            if sets[candidate] != nil { return candidate }
        }
        let wanted = GPBankLoader.instrumentSetName(kind: kind)
        return sets.values.first { $0.instrumentSet == wanted }?.id
    }

    private func bankSample(setId: String, tone: ToneSettings, pitch: Int,
                            note: Note) -> SampleBuffer? {
        guard let bank = bank(forSetId: setId),
              let pick = GPBankLoader.pickSample(
                bank: bank, pitch: pitch, note: note, tone: tone)
        else { return nil }
        let key = "\(bank.id)|\(pick.wave.file)"
        lock.lock()
        if let cached = bankWaveCache[key] {
            touchCache(key: key, order: &bankCacheOrder)
            lock.unlock()
            return SampleBuffer(samples: cached.samples,
                                sampleRate: cached.sampleRate,
                                rootPitch: Double(pick.sample.midi)
                                    - pick.wave.repitch,
                                gainDb: pick.wave.gainDb,
                                peak: cached.peak)
        }
        lock.unlock()

        guard let data = GPBankLoader.waveData(bank: bank,
                                               fileName: pick.wave.file),
              let decoded = Self.decodeOggVorbis(data: data)
        else { return nil }
        let buffer = SampleBuffer(samples: decoded.samples,
                                  sampleRate: decoded.sampleRate,
                                  rootPitch: Double(pick.sample.midi)
                                    - pick.wave.repitch,
                                  gainDb: pick.wave.gainDb)
        lock.lock()
        storeInCache(buffer, key: key, cache: &bankWaveCache,
                     order: &bankCacheOrder, bytes: &bankCacheBytes,
                     cap: Self.bankByteCap)
        lock.unlock()
        return buffer
    }

    /// Ogg Vorbis via vendored stb_vorbis (bridging header).
    static func decodeOggVorbis(data: Data)
        -> (samples: [Float], sampleRate: Double)? {
        var channels: Int32 = 0
        var sampleRate: Int32 = 0
        var output: UnsafeMutablePointer<Int16>?
        let frames = data.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress
            else { return -1 }
            return stb_vorbis_decode_memory(
                base, Int32(data.count), &channels, &sampleRate, &output)
        }
        guard frames > 0, channels > 0, sampleRate > 0, let output
        else { return nil }
        defer { free(output) }
        let total = Int(frames) * Int(channels)
        var mono = [Float](repeating: 0, count: Int(frames))
        for frame in 0..<Int(frames) {
            var sum: Float = 0
            for channel in 0..<Int(channels) {
                sum += Float(output[frame * Int(channels) + channel]) / 32768
            }
            mono[frame] = sum / Float(channels)
        }
        _ = total
        return (mono, Double(sampleRate))
    }

    // MARK: Bookmark persistence for the library folder

    private static let bookmarkKey = "gpLibraryFolderBookmark"

    func saveBookmark(folder: URL) {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        // Non-sandboxed direct build: security-scope bookmarks may
        // fail, fall back to a plain bookmark (path access is free).
        let data = (try? folder.bookmarkData(
            options: options, includingResourceValuesForKeys: nil,
            relativeTo: nil)) ?? (try? folder.bookmarkData(
            options: [], includingResourceValuesForKeys: nil,
            relativeTo: nil))
        if let data {
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        }
    }

    /// Restores the remembered library folder, if any. Returns the URL
    /// with security-scoped access already started (caller keeps it).
    func restoreBookmarkedFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey)
        else { return nil }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: data, options: options,
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else {
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }
}
