import Foundation
import CoreGraphics
import CoreText

/// Export matrix: full-mix WAV, per-track stems, paginated PDF
/// (current track or all tracks) and MusicXML with a loss report.
/// Audio renders reuse the streaming synth (`Synth.render`) with the
/// current mixer/tone/transpose settings, off the main actor.
enum ExportService {

    struct AudioSettings: Sendable {
        var score: Score
        var tones: [Int: ToneSettings]
        var mutedTracks: Set<Int>
        var soloTracks: Set<Int>
        var focusTrack: Int?
        var transpose: Int
        var capoSimulation: Int
        var speed: Double
        var synthMuted: Bool
        /// Export the performance as played: repeats expanded
        /// (default) or the written form only.
        var expandRepeats: Bool = true
        /// Practice speed is a rehearsal aid, not part of the
        /// song: exports render at written tempo unless the
        /// user explicitly asks to keep the practice speed.
        var usePracticeSpeed: Bool = false
        var a4Reference: Double = 440
    }

    private static func options(_ settings: AudioSettings,
                                stemTrack: Int?,
                                sampleProvider: NoteSampleProvider?)
        -> RenderOptions {
        var options = RenderOptions()
        options.speed = settings.usePracticeSpeed ? settings.speed : 1
        options.repeatExpand = settings.expandRepeats
        options.a4Reference = settings.a4Reference
        options.tones = settings.tones
        options.transpose = settings.transpose
        options.capoSimulation = settings.capoSimulation
        options.sampleProvider = sampleProvider
        options.tailSeconds = 1.5
        if let stemTrack {
            // Stems ignore mute/solo/focus: every track renders at
            // its own mixer volume/pan, ready for a DAW. The
            // master gain is referenced to the full track set so
            // a stem keeps its in-mix level (stems sum to the
            // mix balance, not to N solo-normalized renders).
            options.focusTrack = stemTrack
            options.gainReferenceTracks =
                Array(settings.score.tracks.indices)
        } else if settings.synthMuted {
            options.mutedTracks = Set(settings.score.tracks.indices)
        } else {
            options.mutedTracks = settings.mutedTracks
            options.soloTracks = settings.soloTracks
            options.focusTrack = settings.focusTrack
        }
        return options
    }

    // MARK: Streaming audio export with cancellation
    //
    // Renders window by window (RenderSession) and writes PCM
    // incrementally, so a long score never resides in memory as
    // one Float buffer + one Data copy. Cancellation is checked
    // between windows; DocumentStore invalidates in-flight
    // exports when the score changes, so an export of the old
    // song cannot finish and pop a save panel over the new one
    // (the legacy Data APIs below return empty on invalidation;
    // the UI should treat empty as "cancelled, do not present").

    enum ExportError: Error, Equatable, Sendable {
        case cancelled
        case tooLarge
    }

    private static let generationLock = NSLock()
    private static var exportGeneration = 0

    /// Token for an export starting now.
    static func beginExport() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return exportGeneration
    }

    /// Cancels every in-flight export (score changed / new song).
    static func invalidateInFlightExports() {
        generationLock.lock()
        exportGeneration += 1
        generationLock.unlock()
    }

    private static func isCurrent(_ generation: Int) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == exportGeneration
    }

    private static let exportWindowSeconds = 8.0

    /// Streams the full mix to `url`. Throws `.cancelled` when
    /// the task is cancelled or the export was invalidated
    /// (score switch); the partial file is removed either way.
    static func writeWav(settings: AudioSettings,
                         sampleProvider: NoteSampleProvider?,
                         to url: URL,
                         generation: Int? = nil) throws {
        try writeWav(settings: settings, stemTrack: nil,
                     sampleProvider: sampleProvider, to: url,
                     generation: generation ?? beginExport())
    }

    private static func writeWav(settings: AudioSettings,
                                 stemTrack: Int?,
                                 sampleProvider: NoteSampleProvider?,
                                 to url: URL,
                                 generation: Int) throws {
        let session = RenderSession(
            score: settings.score,
            options: options(settings, stemTrack: stemTrack,
                             sampleProvider: sampleProvider))
        let plan = session.plan
        guard plan.totalSeconds.isFinite, plan.totalSeconds >= 0
        else { throw ExportError.tooLarge }
        // RIFF limit is checked before rendering a single window.
        let estimatedFrames = Int64(
            (plan.totalSeconds * plan.sampleRate).rounded(.up))
        do {
            try WavWriter.checkFrameCount(estimatedFrames)
        } catch {
            throw ExportError.tooLarge
        }
        let writer: WavWriter.StreamWriter
        do {
            writer = try WavWriter.StreamWriter(
                url: url, sampleRate: plan.sampleRate)
        } catch let error as WavWriter.WavError {
            throw error == .cancelled
                ? ExportError.cancelled : ExportError.tooLarge
        }
        do {
            var start = 0.0
            while start < plan.totalSeconds {
                if Task.isCancelled || !isCurrent(generation) {
                    throw ExportError.cancelled
                }
                let duration = min(exportWindowSeconds,
                                   plan.totalSeconds - start)
                let samples = session.renderWindow(
                    start: start, duration: duration)
                if Task.isCancelled || !isCurrent(generation) {
                    throw ExportError.cancelled
                }
                try writer.write(samples: samples)
                start += duration
            }
            try writer.finish()
        } catch {
            writer.abort()
            try? FileManager.default.removeItem(at: url)
            if let wavError = error as? WavWriter.WavError {
                throw wavError == .cancelled
                    ? ExportError.cancelled : ExportError.tooLarge
            }
            throw error
        }
    }

    /// Streams one WAV per track into `directory` (created if
    /// needed), returning the written file URLs. On cancel,
    /// every file this call created is removed.
    ///
    /// Single render session for all stems: every track is a
    /// stem, the premix is empty (all tracks excluded), and each
    /// window is rendered once per track and streamed to that
    /// track's writer. The old shape built one focus session per
    /// track and re-rendered the whole timeline per stem, which
    /// also threw away the synth voice cache between stems.
    /// Levels are unchanged: the master gain is still referenced
    /// to the full track set and each stem applies its own
    /// gain/pan exactly as the focus render did, so stems still
    /// sum to the mix balance. Nothing is read back into memory.
    @discardableResult
    static func writeStems(settings: AudioSettings,
                           sampleProvider: NoteSampleProvider?,
                           toDirectory directory: URL,
                           generation: Int? = nil) throws -> [URL] {
        let generation = generation ?? beginExport()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let trackIndexes = Array(settings.score.tracks.indices)
        guard !trackIndexes.isEmpty else { return [] }
        var options = options(settings, stemTrack: nil,
                              sampleProvider: sampleProvider)
        // Stems ignore mute/solo/focus/synthMuted: every track
        // renders at its own mixer volume/pan, ready for a DAW.
        options.mutedTracks = []
        options.soloTracks = []
        options.focusTrack = nil
        options.excludedTracks = Set(trackIndexes)
        options.stemTrackIndexes = Set(trackIndexes)
        options.gainReferenceTracks = trackIndexes
        let session = RenderSession(score: settings.score,
                                    options: options)
        let plan = session.plan
        guard plan.totalSeconds.isFinite, plan.totalSeconds >= 0
        else { throw ExportError.tooLarge }
        let estimatedFrames = Int64(
            (plan.totalSeconds * plan.sampleRate).rounded(.up))
        do {
            try WavWriter.checkFrameCount(estimatedFrames)
        } catch {
            throw ExportError.tooLarge
        }
        var urls: [URL] = []
        var writers: [Int: WavWriter.StreamWriter] = [:]
        do {
            for index in trackIndexes {
                let track = settings.score.tracks[index]
                let safeName = track.name.isEmpty
                    ? "Track \(index + 1)"
                    : track.name
                        .replacingOccurrences(of: "/", with: "-")
                        .replacingOccurrences(of: ":", with: "-")
                // Index prefix already disambiguates equal track
                // names; the suffix guard only fires if a name
                // itself collides after sanitizing, where two
                // simultaneous writers must never share one file.
                var url = directory.appendingPathComponent(
                    String(format: "%02d %@.wav", index + 1, safeName))
                var suffix = 2
                while urls.contains(url) {
                    url = directory.appendingPathComponent(
                        String(format: "%02d %@ (%d).wav",
                               index + 1, safeName, suffix))
                    suffix += 1
                }
                urls.append(url)
                writers[index] = try WavWriter.StreamWriter(
                    url: url, sampleRate: plan.sampleRate)
            }
            var start = 0.0
            while start < plan.totalSeconds {
                if Task.isCancelled || !isCurrent(generation) {
                    throw ExportError.cancelled
                }
                let duration = min(exportWindowSeconds,
                                   plan.totalSeconds - start)
                for index in trackIndexes {
                    if Task.isCancelled || !isCurrent(generation) {
                        throw ExportError.cancelled
                    }
                    let samples = session.renderStemWindow(
                        trackIndex: index, start: start,
                        duration: duration)
                    try writers[index]?.write(samples: samples)
                }
                start += duration
            }
            for index in trackIndexes {
                try writers[index]?.finish()
            }
            return urls
        } catch {
            for writer in writers.values { writer.abort() }
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
            if let wavError = error as? WavWriter.WavError {
                throw wavError == .cancelled
                    ? ExportError.cancelled : ExportError.tooLarge
            }
            throw error
        }
    }

    /// Full-mix WAV data for the current save-panel flow. The
    /// render itself streams through a temp file (bounded
    /// memory); the Data the panel API requires is memory-mapped
    /// (.mappedIfSafe), not read back into RAM -- pages fault in
    /// on save and stay evictable, and the mapping stays valid
    /// after the temp file is unlinked. Empty Data =
    /// cancelled/invalidated/too large:
    /// callers must not present a save panel for it.
    /// Call from a detached task.
    static func wavData(settings: AudioSettings,
                        sampleProvider: NoteSampleProvider?) -> Data {
        let generation = beginExport()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "instpro-export-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try writeWav(settings: settings,
                         sampleProvider: sampleProvider, to: url,
                         generation: generation)
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            return Data()
        }
    }

    /// One WAV per track: (file name, data). Same streaming,
    /// memory-mapped (no read-back into RAM: a 16-stem export
    /// used to pin ~675 MB of Data) and empty-on-cancel contract
    /// as `wavData`. Callers that can write to a chosen folder
    /// should prefer `writeStems`, which never materializes Data
    /// at all. Call detached.
    static func stems(settings: AudioSettings,
                      sampleProvider: NoteSampleProvider?)
        -> [(name: String, data: Data)] {
        let generation = beginExport()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "instpro-stems-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let urls = try writeStems(
                settings: settings, sampleProvider: sampleProvider,
                toDirectory: directory, generation: generation)
            return try urls.map {
                (name: $0.lastPathComponent,
                 data: try Data(contentsOf: $0,
                                options: .mappedIfSafe))
            }
        } catch {
            return []
        }
    }

    // MARK: PDF

    /// A4 portrait, dark-on-light print layout independent of the
    /// screen zoom: fixed measures per system from the time
    /// signature (4/4 -> 4), justified rows, paginated by system.
    /// `trackIndexes` nil = all tracks (each starts a new page).
    static func pdfData(score: Score, trackIndexes: [Int]?,
                        showChords: Bool,
                        chordTimeline: [ChordEvent]) -> Data {
        let pageWidth = 595.0
        let pageHeight = 842.0
        let margin = 42.0
        let contentWidth = pageWidth - margin * 2
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth,
                              height: pageHeight)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer,
                                      mediaBox: &mediaBox, nil)
        else { return Data() }

        let indexes = trackIndexes ?? Array(score.tracks.indices)
        let title = score.title.isEmpty ? "Untitled" : score.title
        for trackIndex in indexes {
            guard let track = score.tracks[safe: trackIndex] else {
                continue
            }
            let layout = TabLayoutEngine.layout(
                score: score, trackIndex: trackIndex,
                availableWidth: contentWidth, zoom: 0.92,
                showChords: showChords, showStaff: false)
            drawTrackPages(context: context, score: score,
                           track: track, trackIndex: trackIndex,
                           layout: layout, title: title,
                           pageWidth: pageWidth, pageHeight: pageHeight,
                           margin: margin, chordTimeline: chordTimeline)
        }
        context.closePDF()
        return data as Data
    }

    private static func drawTrackPages(
        context: CGContext, score: Score, track: Track,
        trackIndex: Int, layout: TabLayout, title: String,
        pageWidth: Double, pageHeight: Double, margin: Double,
        chordTimeline: [ChordEvent]
    ) {
        let headerHeight = 64.0
        let footerHeight = 36.0
        let usableHeight = pageHeight - margin * 2 - headerHeight
            - footerHeight
        // Group systems into pages.
        var pages: [[TabLayout.SystemPosition]] = []
        var current: [TabLayout.SystemPosition] = []
        var usedHeight = 0.0
        for system in layout.systems {
            if !current.isEmpty, usedHeight + system.height > usableHeight {
                pages.append(current)
                current = []
                usedHeight = 0
            }
            current.append(system)
            usedHeight += system.height
        }
        if !current.isEmpty || pages.isEmpty { pages.append(current) }

        let starts = score.measureStartQuarters()
        for (pageIndex, systems) in pages.enumerated() {
            context.beginPDFPage(nil)
            // Paper background.
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1,
                                         alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: pageWidth,
                                height: pageHeight))
            let topY = pageHeight - margin
            drawText(title, size: 17, bold: true,
                     at: CGPoint(x: margin, y: topY - 18),
                     context: context)
            let subtitle = [score.artist, track.name]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            drawText(subtitle, size: 11, bold: false,
                     at: CGPoint(x: margin, y: topY - 36),
                     context: context)
            drawText("\(Int(score.tempo.rounded())) BPM", size: 11,
                     bold: false,
                     at: CGPoint(x: pageWidth - margin - 70,
                                 y: topY - 18),
                     context: context)
            drawText("\(pageIndex + 1) / \(pages.count)", size: 9,
                     bold: false,
                     at: CGPoint(x: pageWidth / 2 - 14, y: margin - 6),
                     context: context)

            var cursorY = topY - headerHeight
            for system in systems {
                drawSystem(context: context, score: score, track: track,
                           trackIndex: trackIndex, layout: layout,
                           system: system, originX: margin,
                           topY: cursorY, starts: starts,
                           chordTimeline: chordTimeline)
                cursorY -= system.height
            }
            context.endPDFPage()
        }
    }

    private static func drawSystem(
        context: CGContext, score: Score, track: Track,
        trackIndex: Int, layout: TabLayout,
        system: TabLayout.SystemPosition, originX: Double,
        topY: Double, starts: [Double], chordTimeline: [ChordEvent]
    ) {
        // Layout y grows downward from system.y; PDF y grows upward
        // from the system top edge.
        func pdfY(_ layoutY: Double) -> Double {
            topY - (layoutY - system.y)
        }
        let stringCount = track.stringCount
        let tabTopLayout = system.y + layout.staffTopPadding
        let tabBottomLayout = tabTopLayout
            + Double(max(0, stringCount - 1)) * layout.stringSpacing
        let leftX = originX + layout.leftMargin
        let rightX = originX + system.endX

        context.setStrokeColor(CGColor(red: 0.55, green: 0.55,
                                       blue: 0.55, alpha: 1))
        context.setLineWidth(0.7)
        for line in 0..<stringCount {
            let y = pdfY(tabTopLayout + Double(line) * layout.stringSpacing)
            context.move(to: CGPoint(x: leftX, y: y))
            context.addLine(to: CGPoint(x: rightX, y: y))
            context.strokePath()
        }
        // String names.
        let flat = PitchName.preferFlats(score: score)
        for index in 0..<min(stringCount, track.tuning.count) {
            let name = PitchName.name(
                pitchClass: track.tuning[index] + track.capo,
                preferFlats: flat)
            drawText(name, size: 9, bold: false,
                     at: CGPoint(x: originX + layout.leftMargin - 52,
                                 y: pdfY(tabTopLayout
                                         + Double(index)
                                         * layout.stringSpacing) - 3),
                     context: context)
        }

        for placement in layout.measures
        where placement.systemIndex == system.index {
            let measureIndex = placement.measureIndex
            guard let measure = track.measures[safe: measureIndex]
            else { continue }
            let x = originX + placement.x
            context.setStrokeColor(CGColor(red: 0.3, green: 0.3,
                                           blue: 0.3, alpha: 1))
            context.setLineWidth(0.9)
            context.move(to: CGPoint(x: x, y: pdfY(tabTopLayout)))
            context.addLine(to: CGPoint(x: x, y: pdfY(tabBottomLayout)))
            context.strokePath()
            if measureIndex == track.measures.count - 1 {
                let endX = x + placement.width
                context.move(to: CGPoint(x: endX,
                                         y: pdfY(tabTopLayout)))
                context.addLine(to: CGPoint(x: endX,
                                            y: pdfY(tabBottomLayout)))
                context.strokePath()
            }
            drawText("\(measureIndex + 1)", size: 8, bold: false,
                     at: CGPoint(x: x + 2, y: pdfY(system.y + 12)),
                     context: context)
            if let section = measure.sectionName, !section.isEmpty {
                drawText(section, size: 10, bold: true,
                         at: CGPoint(x: x + 30, y: pdfY(system.y + 12)),
                         context: context)
            }
            // Chord names.
            let measureStart = starts[safe: measureIndex] ?? 0
            for event in chordTimeline
            where event.quarter >= measureStart
                && event.quarter < measureStart + measure.quarterNotes {
                if let cursor = layout.cursorPosition(
                    quarter: event.quarter, trackIndex: trackIndex) {
                    drawText(event.name, size: 10, bold: true,
                             at: CGPoint(x: originX + cursor.x,
                                         y: pdfY(system.y + 30)),
                             context: context)
                }
            }
            // Fret numbers.
            for (voiceIndex, voice) in measure.voices.enumerated() {
                for (beatIndex, beat) in voice.enumerated() {
                    guard let position = layout.beats.first(where: {
                        $0.measureIndex == measureIndex
                            && $0.voiceIndex == voiceIndex
                            && $0.beatIndex == beatIndex
                    }) else { continue }
                    if beat.isRest || beat.notes.isEmpty {
                        drawText("𝄾", size: 12, bold: false,
                                 at: CGPoint(
                                    x: originX + position.x,
                                    y: pdfY((tabTopLayout
                                             + tabBottomLayout) / 2) - 4),
                                 context: context)
                        continue
                    }
                    for note in beat.notes {
                        let label = note.techniques.contains(.deadNote)
                            ? "x" : "\(note.fret)"
                        let y = pdfY(tabTopLayout
                                     + Double(note.string - 1)
                                     * layout.stringSpacing)
                        // Knock out the string line behind the number.
                        context.setFillColor(CGColor(
                            red: 1, green: 1, blue: 1, alpha: 1))
                        context.fill(CGRect(
                            x: originX + position.x - 1, y: y - 5,
                            width: Double(label.count) * 7 + 4,
                            height: 10))
                        drawText(label, size: 10, bold: false,
                                 at: CGPoint(x: originX + position.x,
                                             y: y - 3.5),
                                 context: context)
                    }
                }
            }
        }
    }

    private static func drawText(_ text: String, size: Double,
                                 bold: Bool, at point: CGPoint,
                                 context: CGContext) {
        let fontName = bold ? "Helvetica-Bold" : "Helvetica"
        let font = CTFontCreateWithName(fontName as CFString,
                                        CGFloat(size), nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(
                kCTForegroundColorAttributeName as String):
                CGColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes))
        context.textPosition = point
        CTLineDraw(line, context)
    }
}
