import Foundation

// MARK: - Tab layout engine (pure geometry, no UI dependencies)
//
// Lays measures out in systems (rows). Each beat gets an x position
// proportional to its duration with a minimum width, so fast passages
// stay readable. The SwiftUI Canvas renderer and the hit-tester both
// consume this layout, guaranteeing they agree.

public struct TabLayout: Sendable {
    public struct BeatPosition: Equatable, Sendable {
        public let trackIndex: Int
        public let measureIndex: Int
        public let voiceIndex: Int
        public let beatIndex: Int
        /// X within the whole canvas.
        public let x: Double
        /// Width allotted to this beat.
        public let width: Double
        /// Musical start position in quarter notes.
        public let startQuarter: Double
    }

    public struct MeasurePosition: Equatable, Sendable {
        public let measureIndex: Int
        public let systemIndex: Int
        public let x: Double
        public let width: Double
        public let startQuarter: Double
    }

    public struct SystemPosition: Equatable, Sendable {
        public let index: Int
        public let y: Double
        public let height: Double
        public let firstMeasure: Int
        public let lastMeasure: Int
        /// Right edge of the last measure in this system.
        public let endX: Double
        /// True when the system was stretched to the full width.
        public let justified: Bool
    }

    public let beats: [BeatPosition]
    /// Voice-0 beats in musical order, precomputed for binary-search
    /// cursor lookups (the 60 fps cursor calls this every frame; it
    /// used to filter + linear-scan every beat in the score).
    public let primaryBeats: [BeatPosition]
    public let measures: [MeasurePosition]
    public let systems: [SystemPosition]
    public let contentWidth: Double
    public let contentHeight: Double
    public let stringSpacing: Double
    public let staffTopPadding: Double
    public let leftMargin: Double

    /// Y of a string line within a system (string 1 = top line).
    public func stringY(system: SystemPosition, string: Int) -> Double {
        system.y + staffTopPadding + Double(max(1, string) - 1) * stringSpacing
    }

    /// Placement for a measure. Placements are appended in
    /// measure order, so this is a direct index (verified, with a
    /// linear fallback) instead of the `measures.first(where:)`
    /// scans the canvas used to run per body evaluation / cursor
    /// frame over all 348 placements of a long score.
    public func measurePlacement(forMeasure measureIndex: Int)
        -> MeasurePosition? {
        if measures.indices.contains(measureIndex),
           measures[measureIndex].measureIndex == measureIndex {
            return measures[measureIndex]
        }
        return measures.first { $0.measureIndex == measureIndex }
    }

    public func system(forMeasure measureIndex: Int) -> SystemPosition? {
        var low = 0
        var high = systems.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let system = systems[mid]
            if measureIndex < system.firstMeasure {
                high = mid - 1
            } else if measureIndex > system.lastMeasure {
                low = mid + 1
            } else {
                return system
            }
        }
        return nil
    }

    /// Interpolated cursor x/y for a musical position (quarter notes),
    /// based on the selected track's beats. Binary search over the
    /// precomputed primary-voice beats: O(log n) per call, safe at
    /// 60 fps. (Previously: filter all beats + linear scan per call.)
    public func cursorPosition(quarter: Double, trackIndex: Int)
        -> (x: Double, system: SystemPosition)? {
        guard let first = primaryBeats.first,
              first.trackIndex == trackIndex else { return nil }
        if quarter <= first.startQuarter {
            guard let system = system(forMeasure: first.measureIndex)
            else { return nil }
            return (first.x, system)
        }
        var low = 0
        var high = primaryBeats.count - 1
        var index = 0
        while low <= high {
            let mid = (low + high) / 2
            if primaryBeats[mid].startQuarter <= quarter {
                index = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let beat = primaryBeats[index]
        let nextQuarter = index + 1 < primaryBeats.count
            ? primaryBeats[index + 1].startQuarter
            : beat.startQuarter + 1
        guard let system = system(forMeasure: beat.measureIndex)
        else { return nil }
        if quarter >= nextQuarter {
            // Past the last beat (or in a gap): clamp to its end.
            return (beat.x + beat.width, system)
        }
        let fraction = nextQuarter > beat.startQuarter
            ? (quarter - beat.startQuarter)
                / (nextQuarter - beat.startQuarter)
            : 0
        return (beat.x + beat.width * fraction, system)
    }

    /// Finds the beat nearest to a canvas point (for tap-to-select/seek).
    public func beat(atX x: Double, y: Double, trackIndex: Int) -> BeatPosition? {
        guard let system = systems.first(where: {
            y >= $0.y && y <= $0.y + $0.height
        }) else { return nil }
        let candidates = beats.filter {
            $0.trackIndex == trackIndex && $0.voiceIndex == 0
                && $0.measureIndex >= system.firstMeasure
                && $0.measureIndex <= system.lastMeasure
        }
        return candidates.min { a, b in
            abs(a.x + a.width / 2 - x) < abs(b.x + b.width / 2 - x)
        }
    }

    /// String number nearest to a y coordinate within a system.
    public func string(atY y: Double, system: SystemPosition, stringCount: Int) -> Int {
        let relative = (y - system.y - staffTopPadding) / stringSpacing
        return max(1, min(stringCount, Int(relative.rounded()) + 1))
    }
}

public enum TabLayoutEngine: Sendable {
    /// - Parameters:
    ///   - availableWidth: width to wrap systems into; pass a huge value
    ///     for single-row horizontal scrolling.
    ///   - zoom: multiplies all horizontal metrics.
    /// - measuresPerRow: 0 = automatic (by time signature, with
    ///   narrow-window and very-dense-measure caps); >0 fixes the
    ///   number of measures per system (section / repeat breaks
    ///   may still end a system early).
    public static func layout(score: Score, trackIndex: Int,
                              availableWidth: Double, zoom: Double,
                              showChords: Bool = true,
                              showStaff: Bool = false,
                              measuresPerRow: Int = 0) -> TabLayout {
        let stringSpacing = 15.0 * max(0.6, min(2.0, zoom))
        // Room above the tab staff for chord names and, optionally, a
        // standard-notation staff (matches the web layout metrics).
        let staffTopPadding = (showChords ? 54.0 : 30.0)
            + (showStaff ? 58.0 : 0)
        // 48: rhythm stems (+26) and lyrics (+28) plus the
        // crescendo/decrescendo hairpin lane at tabBottom + 40.
        let systemBottomPadding = 48.0
        // Score-head reserve (GP layout): tuning-name column and a
        // separate TAB-letter column left of the staff lines, so
        // neither lands on the other. Tuning names right-align at
        // leftMargin-36, TAB letters center at leftMargin-16.
        let leftMargin = 76.0
        let track = score.tracks[safe: trackIndex]
        let stringCount = track?.stringCount ?? 6
        let staffHeight = staffTopPadding
            + Double(max(1, stringCount - 1)) * stringSpacing
            + systemBottomPadding

        guard let track else {
            return TabLayout(beats: [], primaryBeats: [],
                             measures: [], systems: [],
                             contentWidth: availableWidth.isFinite
                                 ? max(1, availableWidth) : 1,
                             contentHeight: staffHeight,
                             stringSpacing: stringSpacing,
                             staffTopPadding: staffTopPadding,
                             leftMargin: leftMargin)
        }

        let measureStarts = score.measureStartQuarters()
        let zoomC = max(0.5, min(2.5, zoom))
        let rightMargin = 16.0
        let wrap = availableWidth < 10000
        let innerWidth = wrap ? max(200, availableWidth - leftMargin - rightMargin)
                              : Double.greatestFiniteMagnitude
        // Measure content weights: beat count + note density, clamped.
        let weights: [Double] = track.measures.map { measure in
            var beats = 0, notes = 0
            for voice in measure.voices {
                beats = max(beats, voice.count)
                notes = max(notes, voice.reduce(0) { $0 + $1.notes.count })
            }
            let quarters = max(1, measure.quarterNotes)
            return max(0.7, min(4.2, 0.55 + 0.20 * Double(beats)
                                 + 0.06 * Double(notes) + 0.10 * quarters))
        }
        // Measures per system by time signature (~16 quarters/row):
        // 4/4, 3/4, 6/8 -> 4; 5/4 -> 3; 7/4 and wider -> 2.
        // Window/zoom only stretches widths; very narrow -> 2.
        func perSystem(for measure: Measure) -> Int {
            if measuresPerRow > 0 { return measuresPerRow }
            let q = max(1, measure.quarterNotes)
            var n = q >= 6 ? 2 : (q >= 4.5 ? 3 : 4)
            if wrap, innerWidth < 560 { n = min(n, 2) }
            return n
        }
        // Time-signature reserve: where the signature is drawn
        // (system start / on change, matching TabCanvasView) it
        // owns a dedicated zone at the measure's left edge and the
        // first beat starts after it, instead of the signature
        // text landing on the first notes. Extra width beyond the
        // normal 16pt left pad: signature x (6, or 18 after a
        // repeat-start sign) + text (~7pt/char at 11pt bold serif)
        // + 8pt gap before the first note glyph.
        func sigExtra(for mi: Int, systemStart: Bool) -> Double {
            let measure = track.measures[mi]
            let previous = mi > 0 ? track.measures[mi - 1] : nil
            guard systemStart
                || previous?.timeSignatureNumerator
                    != measure.timeSignatureNumerator
                || previous?.timeSignatureDenominator
                    != measure.timeSignatureDenominator
            else { return 0 }
            let chars = "\(measure.timeSignatureNumerator)"
                .count + 1
                + "\(measure.timeSignatureDenominator)".count
            let sigX = measure.repeatStart ? 18.0 : 6.0
            return max(0, (sigX + Double(chars) * 7.0 + 8) * zoomC - 16 * zoomC)
        }
        let targetPerSystem = wrap
            ? (measuresPerRow > 0 ? measuresPerRow : 4)
            : max(1, track.measures.count)
        let minMeasureW = 120 * zoomC
        // Partition into systems: measures never split; section/repeat
        // starts prefer a break, repeat ends break after.
        var rows: [[Int]] = []
        var row: [Int] = []
        var rowMin = 0.0
        func flush() {
            if !row.isEmpty { rows.append(row); row = []; rowMin = 0 }
        }
        // Density per measure for the very-dense row rule below.
        let density: [(beats: Int, notes: Int)] = track.measures.map {
            measure in
            var beats = 0, notes = 0
            for voice in measure.voices {
                beats = max(beats, voice.count)
                notes = max(notes, voice.reduce(0) { $0 + $1.notes.count })
            }
            return (beats, notes)
        }
        for (mi, measure) in track.measures.enumerated() {
            var rowTarget = (wrap && !row.isEmpty)
                ? perSystem(for: track.measures[row[0]]) : targetPerSystem
            // Very dense measures (32nd/64th runs, tuplets): the row
            // drops to 2 measures so fret numbers stop colliding.
            // 4/4 stays 4 per row unless density forces this.
            if wrap, measuresPerRow <= 0, !row.isEmpty,
               density[mi].beats >= 24 || density[mi].notes >= 44
                || row.contains(where: {
                    density[$0].beats >= 24 || density[$0].notes >= 44
                }) {
                rowTarget = min(rowTarget, 2)
            }
            let sectionBreak = (measure.sectionName != nil
                                || measure.repeatStart)
                && row.count >= rowTarget
            if !row.isEmpty
                && (sectionBreak || row.count >= rowTarget) {
                flush()
            }
            row.append(mi)
            rowMin += minMeasureW * min(weights[mi], 1.6)
            if measure.repeatEndCount > 0, row.count >= 2 { flush() }
        }
        flush()

        var systems: [TabLayout.SystemPosition] = []
        var measurePositions: [TabLayout.MeasurePosition] = []
        var beatPositions: [TabLayout.BeatPosition] = []
        var maxX = leftMargin
        for (systemIndex, rowMeasures) in rows.enumerated() {
            let isLast = systemIndex == rows.count - 1
            let weightSum = max(0.01, rowMeasures.reduce(0) { $0 + weights[$1] })
            let naturalW = rowMeasures.reduce(0) {
                $0 + 230 * zoomC * weights[$1] / 1.15
            }
            // Justify full systems to the right edge; a sparse last
            // system stays left-aligned instead of stretching.
            let justify = wrap && (!isLast || naturalW > innerWidth * 0.72)
            let rowWidth = justify ? innerWidth
                : (wrap ? min(naturalW, innerWidth) : naturalW)
            // minW must never exceed the per-measure share, or the
            // justify correction drives the last width negative
            // (narrow window + high zoom -> invalid geometry).
            let minW = min(105 * zoomC,
                           rowWidth / Double(max(1, rowMeasures.count)))
            let maxW = max(460 * zoomC,
                           rowWidth / Double(max(1, rowMeasures.count)) * 1.8)
            var widths = rowMeasures.map { rowWidth * weights[$0] / weightSum }
            for _ in 0..<8 {
                var fixed = 0.0, freeWeight = 0.0
                var locked = Set<Int>()
                for i in widths.indices {
                    if widths[i] < minW {
                        widths[i] = minW; locked.insert(i); fixed += minW
                    } else if widths[i] > maxW, rowMeasures.count > 1 {
                        widths[i] = maxW; locked.insert(i); fixed += maxW
                    } else {
                        freeWeight += weights[rowMeasures[i]]
                    }
                }
                if locked.isEmpty || freeWeight <= 0 { break }
                let rest = rowWidth - fixed
                if rest <= 0 { break }
                for i in widths.indices where !locked.contains(i) {
                    widths[i] = rest * weights[rowMeasures[i]] / freeWeight
                }
            }
            widths = widths.map { max(1, $0.isFinite ? $0 : 1) }
            if !widths.isEmpty {
                let corrected = widths[widths.count - 1]
                    + rowWidth - widths.reduce(0, +)
                widths[widths.count - 1] = max(1, corrected)
            }
            // Give signature measures their reserve as real width:
            // grow the row when it has room, otherwise redistribute
            // within the justified row width.
            let sigExtras = rowMeasures.enumerated().map {
                sigExtra(for: $0.element, systemStart: $0.offset == 0)
            }
            let sigSum = sigExtras.reduce(0, +)
            if sigSum > 0 {
                if justify || (wrap && rowWidth + sigSum > innerWidth) {
                    let scale = rowWidth / (rowWidth + sigSum)
                    widths = widths.enumerated().map {
                        max(1, ($0.element + sigExtras[$0.offset]) * scale)
                    }
                } else {
                    widths = widths.enumerated().map {
                        $0.element + sigExtras[$0.offset]
                    }
                }
            }
            var x = leftMargin
            for (i, mi) in rowMeasures.enumerated() {
                let measure = track.measures[mi]
                let width = widths[i]
                let measureStart = mi < measureStarts.count
                    ? measureStarts[mi] : Double(mi * 4)
                measurePositions.append(TabLayout.MeasurePosition(
                    measureIndex: mi, systemIndex: systemIndex,
                    x: x, width: width, startQuarter: measureStart))
                // First beat starts after the signature zone.
                let padL = 16.0 + sigExtras[i], padR = 12.0
                let inner = max(40, width - padL - padR)
                for (voiceIndex, voice) in measure.voices.enumerated() {
                    let totalQ = max(0.25, voice.reduce(0) {
                        $0 + $1.quarterNotes
                    })
                    // Square-root duration spacing (engraving
                    // practice): short notes keep a readable slot.
                    let slots = voice.map {
                        max(0.30, pow($0.quarterNotes / totalQ, 0.55))
                    }
                    let slotSum = max(0.01, slots.reduce(0, +))
                    var cursor = measureStart
                    var acc = 0.0
                    for (beatIndex, beat) in voice.enumerated() {
                        beatPositions.append(TabLayout.BeatPosition(
                            trackIndex: trackIndex, measureIndex: mi,
                            voiceIndex: voiceIndex, beatIndex: beatIndex,
                            x: x + padL + inner * acc / slotSum,
                            width: inner * slots[beatIndex] / slotSum,
                            startQuarter: cursor))
                        acc += slots[beatIndex]
                        cursor += beat.quarterNotes
                    }
                }
                x += width
            }
            systems.append(TabLayout.SystemPosition(
                index: systemIndex,
                y: Double(systemIndex) * staffHeight,
                height: staffHeight,
                firstMeasure: rowMeasures.first ?? 0,
                lastMeasure: rowMeasures.last ?? 0,
                endX: x, justified: justify))
            maxX = max(maxX, x)
        }

        let rawWidth = wrap ? max(availableWidth, maxX + rightMargin)
                            : maxX + 24
        return TabLayout(
            beats: beatPositions,
            primaryBeats: beatPositions.filter { $0.voiceIndex == 0 },
            measures: measurePositions,
            systems: systems,
            contentWidth: rawWidth.isFinite ? max(1, rawWidth) : 1,
            contentHeight: max(1, Double(max(1, systems.count))
                               * staffHeight + 16),
            stringSpacing: stringSpacing,
            staffTopPadding: staffTopPadding,
            leftMargin: leftMargin)
    }

}
