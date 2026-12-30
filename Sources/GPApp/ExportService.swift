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
    }

    private static func options(_ settings: AudioSettings,
                                stemTrack: Int?,
                                sampleProvider: NoteSampleProvider?)
        -> RenderOptions {
        var options = RenderOptions()
        options.speed = settings.speed
        options.tones = settings.tones
        options.transpose = settings.transpose
        options.capoSimulation = settings.capoSimulation
        options.sampleProvider = sampleProvider
        options.tailSeconds = 1.5
        if let stemTrack {
            // Stems ignore mute/solo/focus: every track renders at
            // its own mixer volume/pan, ready for a DAW.
            options.focusTrack = stemTrack
        } else if settings.synthMuted {
            options.mutedTracks = Set(settings.score.tracks.indices)
        } else {
            options.mutedTracks = settings.mutedTracks
            options.soloTracks = settings.soloTracks
            options.focusTrack = settings.focusTrack
        }
        return options
    }

    /// Full-mix WAV data. Call from a detached task.
    static func wavData(settings: AudioSettings,
                        sampleProvider: NoteSampleProvider?) -> Data {
        let audio = Synth.render(
            score: settings.score,
            options: options(settings, stemTrack: nil,
                             sampleProvider: sampleProvider))
        return WavWriter.data(samples: audio.samples,
                              sampleRate: audio.sampleRate)
    }

    /// One WAV per track: (file name, data). Call detached.
    static func stems(settings: AudioSettings,
                      sampleProvider: NoteSampleProvider?)
        -> [(name: String, data: Data)] {
        settings.score.tracks.enumerated().map { index, track in
            let audio = Synth.render(
                score: settings.score,
                options: options(settings, stemTrack: index,
                                 sampleProvider: sampleProvider))
            let safeName = track.name.isEmpty
                ? "Track \(index + 1)"
                : track.name.replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ":", with: "-")
            return (name: String(format: "%02d %@.wav", index + 1,
                                 safeName),
                    data: WavWriter.data(samples: audio.samples,
                                         sampleRate: audio.sampleRate))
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
                     at: CGPoint(x: originX + layout.leftMargin - 20,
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
