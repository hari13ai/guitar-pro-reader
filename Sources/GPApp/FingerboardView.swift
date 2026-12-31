import SwiftUI

/// Top bar: fretboard + piano fingering highlights for the notes
/// sounding at the playback cursor (or the selection when stopped),
/// plus the current chord name and diagram.
struct FingerboardView: View {
    @ObservedObject var store: DocumentStore
    /// Observed directly: DocumentStore no longer forwards playback
    /// ticks to the whole tree, so playhead-driven views subscribe
    /// to the coarse (~15 Hz) playback publish themselves.
    @ObservedObject private var playback: PlaybackController
    @ObservedObject private var detected: DetectedPitchState
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _playback = ObservedObject(wrappedValue: store.playback)
        _detected = ObservedObject(wrappedValue: store.feedback.detected)
    }
    @State private var flashPitch: Int? = nil
    /// Manual fingering-view override; nil = automatic by instrument.
    /// Cleared whenever the selected track changes (temporary peek).
    @State private var viewOverride: FingeringView? = nil

    enum FingeringView { case fret, piano, none }

    /// Automatic view by instrument kind: guitar/bass -> fretboard,
    /// piano/keys/organ and other pitched instruments -> keyboard
    /// (pitch display), percussion -> hidden.
    private var autoView: FingeringView {
        guard let track = store.selectedTrack else { return .fret }
        if track.isPercussion { return .none }
        switch store.tone(for: store.selectedTrackIndex).kind {
        case .acoustic, .nylon, .clean, .jazz, .crunch, .lead,
             .mute, .bass:
            return .fret
        default:
            return .piano
        }
    }
    private var effectiveView: FingeringView { viewOverride ?? autoView }

    private var quarter: Double {
        playback.isPlaying
            ? playback.currentQuarter : store.selectionQuarter
    }

    private var activeNotes: [ActiveNote] {
        guard let track = store.selectedTrack else { return [] }
        return Fretboard.activeNotes(track: track, score: store.score,
                                     atQuarter: quarter,
                                     measureStarts: store.measureStarts)
    }

    var body: some View {
        // Computed once per body pass and threaded through: the
        // header label, fretboard/piano canvas and piano range
        // each used to recompute it (finger-assignment included)
        // on every 15 Hz playback publish.
        let notes = activeNotes
        return HStack(alignment: .top, spacing: LayoutGrid.mediumGap) {
            VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
                HStack(spacing: LayoutGrid.gap) {
                    Button {
                        store.fretboardCollapsed.toggle()
                    } label: {
                        Image(systemName: store.fretboardCollapsed
                              ? "chevron.right" : "chevron.down")
                            .font(Theme.metadata.bold())
                            .foregroundColor(Theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .touchHitArea()
                    .accessibilityLabel(language.t(.fingeringArea))
                    .hoverTip(language.t(store.fretboardCollapsed
                                     ? .tipExpandFingering
                                     : .tipCollapseFingering))
                    Text(language.t(.fingeringArea))
                        .font(Theme.sectionHeader)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                    Text(language.t(.fretboardTitle))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(language.t(.fingerLegend))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let track = store.selectedTrack,
                       !track.isPercussion {
                        Text(notes.map { note in
                            var label = language.stringFretLabel(
                                string: note.string, fret: note.fret)
                            if let assignment = note.fingerAssignment {
                                label += " " + language.t(.fingerLabel)
                                    + assignment.label
                                    + (assignment.isFromScore ? "" : "*")
                            }
                            if let right = Fretboard.rightFingerLabel(
                                note.rightFinger) {
                                label += " " + right
                            }
                            return label
                        }.joined(separator: "  "))
                            .font(Theme.controlLabelSmall)
                            .foregroundColor(Theme.selection)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    if store.fretboardCollapsed {
                        Text(currentChordName)
                            .font(Theme.sectionHeader)
                            .foregroundColor(Theme.chord)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    HStack(spacing: 2) {
                        viewButton(.viewAuto, active: viewOverride == nil) {
                            viewOverride = nil
                        }
                        viewButton(.viewFret,
                                   active: viewOverride == .fret) {
                            viewOverride = .fret
                        }
                        viewButton(.viewPiano,
                                   active: viewOverride == .piano) {
                            viewOverride = .piano
                        }
                    }
                    Button(store.fretboardCollapsed
                           ? language.t(.expand) : language.t(.collapse)) {
                        store.fretboardCollapsed.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.secondaryText)
                    .hoverTip(language.t(store.fretboardCollapsed
                                     ? .tipExpandFingering
                                     : .tipCollapseFingering))
                }
                if !store.fretboardCollapsed {
                    switch effectiveView {
                    case .none:
                        Text(language.t(.percussionHidden))
                            .font(Theme.controlLabelSmall)
                            .foregroundColor(Theme.secondaryText)
                            .frame(height: 40)
                    case .fret:
                        fretboardCanvas(notes: notes)
                            .frame(height: 110)
                    case .piano:
                        pianoCanvas(notes: notes)
                            .frame(height: 110)
                            .frame(maxWidth: 1100)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            if !store.fretboardCollapsed {
                chordBox
                    .frame(width: 124)
            }
        }
        .padding(.horizontal, Theme.stripPaddingH)
        .padding(.vertical, Theme.stripPaddingV)
        .background(Theme.panel)
        .onChange(of: store.selectedTrackIndex) { _ in
            viewOverride = nil
        }
    }

    private func viewButton(_ key: LKey, active: Bool,
                            action: @escaping () -> Void) -> some View {
        let tip: LKey = key == .viewFret ? .tipViewFret
            : key == .viewPiano ? .tipViewPiano : .tipViewAuto
        return Button(language.t(key), action: action)
            .buttonStyle(.plain)
            .font(Theme.controlLabelSmall)
            .padding(.horizontal, LayoutGrid.gap)
            .padding(.vertical, 2)
            .frame(minHeight: max(LayoutGrid.smallControl,
                                  LayoutGrid.touchTarget))
            .background(active ? Theme.accentOrange : Color.clear)
            .foregroundColor(active ? Theme.onAccent : Theme.secondaryText)
            .cornerRadius(Theme.controlRadius)
            .hoverTip(language.t(tip))
    }

    private var currentChordName: String {
        let event = ChordTimeline.current(in: store.chordTimeline,
                                          atQuarter: quarter)
        guard let event else { return "" }
        return TabCanvasView.transposeChordName(
            event.name, by: store.transpose + store.capoSimulation,
            preferFlats: store.preferFlats)
    }

    private var chordBox: some View {
        let event = ChordTimeline.current(in: store.chordTimeline,
                                          atQuarter: quarter)
        let flat = store.preferFlats
        return VStack(spacing: 2) {
            Text(language.t(.currentChord))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
            Text(event.map {
                TabCanvasView.transposeChordName(
                    $0.name, by: store.transpose + store.capoSimulation,
                    preferFlats: flat)
            } ?? "—")
                .font(.title3.bold())
                .foregroundColor(Theme.chord)
                // Long chord names (e.g. F#m7b5) shrink instead of
                // truncating inside the fixed-width box.
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            if let event, !event.frets.isEmpty {
                ChordDiagramView(frets: event.frets,
                                 baseFret: max(1, event.baseFret))
                    .frame(width: 92, height: 80)
            } else {
                Text(language.t(.chordHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: 80)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        // Inset well inside the fingering strip, same radius/border
        // language as the fretboard board next to it.
        .insetCard()
    }

    // MARK: Fretboard

    private func fretboardCanvas(notes: [ActiveNote]) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            Canvas { context, _ in
                drawFretboard(context: context, width: width,
                              height: height, notes: notes)
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                handleFretboardTap(location, width: width, height: height)
            }
        }
    }

    private func fretboardMetrics(width: CGFloat, height: CGFloat)
        -> (left: CGFloat, fretWidth: CGFloat, stringSpacing: CGFloat,
            top: CGFloat, frets: Int) {
        let frets = 15
        let left: CGFloat = 34
        // Sanitize geometry: narrow/NaN sizes must not produce
        // negative fret widths or string spacing (invalid geometry).
        let safeWidth = width.isFinite ? max(0, width) : 0
        let safeHeight = height.isFinite ? max(0, height) : 0
        let fretWidth = max(0, safeWidth - left - 8)
            / CGFloat(frets + 1)
        let stringCount = store.selectedTrack?.stringCount ?? 6
        // Reserve headroom for the active-note circles (r = 9) at the
        // top string and a full label band under the board for the
        // fret numbers. Previously the numbers were centered 8 pt
        // below a board ending 10 pt from the bottom edge, so their
        // lower half was clipped by the 110 pt canvas.
        let labelBand: CGFloat = 17
        let topInset: CGFloat = 11
        let available = max(0, safeHeight - topInset - labelBand - 4)
        let spacing = stringCount > 1
            ? min(20, available / CGFloat(stringCount - 1)) : 14
        let boardHeight = CGFloat(max(1, stringCount - 1)) * spacing
        let top = topInset
            + max(0, (available - boardHeight) / 2)
        return (left, fretWidth, spacing, top, frets)
    }

    private func drawFretboard(context: GraphicsContext, width: CGFloat,
                               height: CGFloat, notes: [ActiveNote]) {
        guard let track = store.selectedTrack else { return }
        let metrics = fretboardMetrics(width: width, height: height)
        let flat = store.preferFlats

        // Board
        let board = CGRect(x: metrics.left, y: metrics.top - 4,
                           width: metrics.fretWidth * CGFloat(metrics.frets + 1),
                           height: CGFloat(track.stringCount - 1)
                               * metrics.stringSpacing + 8)
        context.fill(Path(roundedRect: board,
                          cornerRadius: Theme.panelRadius),
                     with: .color(Theme.inset))
        context.stroke(Path(roundedRect: board,
                            cornerRadius: Theme.panelRadius),
                       with: .color(Theme.hairline), lineWidth: 1)
        // Frets
        for fret in 0...metrics.frets {
            let x = metrics.left + CGFloat(fret + 1) * metrics.fretWidth
            var path = Path()
            path.move(to: CGPoint(x: x, y: board.minY))
            path.addLine(to: CGPoint(x: x, y: board.maxY))
            context.stroke(path,
                           with: .color(fret == 0 ? Theme.text
                                        : Theme.tabLine),
                           lineWidth: fret == 0 ? 3 : 1)
            if fret > 0 {
                // Every fret number, fully inside the reserved label
                // band; inlay frets are brighter and get the dot.
                let isInlay = [3, 5, 7, 9, 12, 15].contains(fret)
                context.draw(
                    Text("\(fret)")
                        .font(.system(size: 10,
                                      weight: isInlay ? .semibold
                                                      : .regular,
                                      design: .monospaced))
                        .foregroundColor(isInlay ? Theme.text
                                                 : Theme.secondaryText),
                    at: CGPoint(x: x - metrics.fretWidth / 2,
                                y: board.maxY + 10), anchor: .center)
                if isInlay {
                    let dotY = board.midY
                    context.fill(
                        Path(ellipseIn: CGRect(
                            x: x - metrics.fretWidth / 2 - 3, y: dotY - 3,
                            width: 6, height: 6)),
                        with: .color(Theme.secondaryText.opacity(0.5)))
                }
            }
        }
        // Capo simulation bar
        if store.capoSimulation > 0 {
            let x = metrics.left
                + CGFloat(store.capoSimulation) * metrics.fretWidth
                + metrics.fretWidth / 2
            var path = Path()
            path.move(to: CGPoint(x: x, y: board.minY))
            path.addLine(to: CGPoint(x: x, y: board.maxY))
            context.stroke(path, with: .color(Theme.accentOrange), lineWidth: 4)
        }
        // Strings + open names
        for index in 0..<min(track.stringCount, track.tuning.count) {
            let y = metrics.top + CGFloat(index) * metrics.stringSpacing
            var path = Path()
            path.move(to: CGPoint(x: metrics.left, y: y))
            path.addLine(to: CGPoint(x: board.maxX, y: y))
            context.stroke(path, with: .color(Theme.rhythm),
                           lineWidth: 0.7 + CGFloat(index) * 0.18)
            let name = PitchName.name(pitchClass: track.tuning[index]
                                      + track.capo, preferFlats: flat)
            context.draw(
                Text(name).font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.secondaryText),
                at: CGPoint(x: metrics.left - 6, y: y), anchor: .trailing)
        }
        // Scale overlay
        if store.scaleRoot >= 0 {
            let intervals = Set(store.scaleMode.intervals)
            for index in 0..<min(track.stringCount,
                                  track.tuning.count) {
                for fret in 0...metrics.frets {
                    let pitch = track.tuning[index] + track.capo + fret
                    let degree = ((pitch - store.scaleRoot) % 12 + 12) % 12
                    guard intervals.contains(degree) else { continue }
                    let isRoot = degree == 0
                    let x = fret == 0
                        ? metrics.left + metrics.fretWidth / 2
                        : metrics.left + CGFloat(fret) * metrics.fretWidth
                            + metrics.fretWidth / 2
                    let y = metrics.top + CGFloat(index) * metrics.stringSpacing
                    context.fill(
                        Path(ellipseIn: CGRect(x: x - 5, y: y - 5,
                                               width: 10, height: 10)),
                        with: .color((isRoot ? Theme.playGreen
                                             : Theme.accentOrange)
                            .opacity(0.55)))
                    context.draw(
                        Text(PitchName.name(pitchClass: pitch,
                                            preferFlats: flat))
                            .font(.system(size: 7, weight: .bold))
                            .foregroundColor(Theme.text),
                        at: CGPoint(x: x, y: y), anchor: .center)
                }
            }
        }
        // Active notes with finger numbers
        for note in notes {
            let displayFret = note.fret + store.capoSimulation
            let x = displayFret == 0
                ? metrics.left + metrics.fretWidth / 2
                : metrics.left + CGFloat(displayFret) * metrics.fretWidth
                    + metrics.fretWidth / 2
            let y = metrics.top + CGFloat(note.string - 1) * metrics.stringSpacing
            let circle = Path(ellipseIn: CGRect(
                x: x - 9, y: y - 9, width: 18, height: 18))
            if note.isDead {
                // Dead note: hollow marker, no finger label
                // (it used to fall back to "0", as if open).
                context.stroke(circle,
                               with: .color(Theme.secondaryText),
                               lineWidth: 1.5)
                continue
            }
            context.fill(circle, with: .color(Theme.accent))
            guard let assignment = note.fingerAssignment else {
                continue
            }
            if !assignment.isFromScore {
                // Suggested finger: dashed ring + italic, so it
                // never reads as fingering written in the score.
                context.stroke(
                    circle,
                    with: .color(Theme.text.opacity(0.8)),
                    style: StrokeStyle(lineWidth: 1,
                                       dash: [3, 2]))
            }
            context.draw(
                Text(assignment.label)
                    .font(assignment.isFromScore
                          ? .system(size: 11, weight: .bold)
                          : .system(size: 11).italic())
                    .foregroundColor(Theme.text),
                at: CGPoint(x: x, y: y), anchor: .center)
        }
        // Note feedback: ring the expected string/fret, dot the
        // pitch actually detected from the input.
        if store.feedback.isEnabled {
            for note in store.feedback.expectedNotes {
                let displayFret = note.fret + store.capoSimulation
                guard displayFret <= metrics.frets,
                      note.string >= 1,
                      note.string <= track.stringCount else { continue }
                let x = displayFret == 0
                    ? metrics.left + metrics.fretWidth / 2
                    : metrics.left + CGFloat(displayFret)
                        * metrics.fretWidth + metrics.fretWidth / 2
                let y = metrics.top + CGFloat(note.string - 1)
                    * metrics.stringSpacing
                context.stroke(
                    Path(ellipseIn: CGRect(x: x - 12, y: y - 12,
                                           width: 24, height: 24)),
                    with: .color(Theme.playGreen), lineWidth: 2.5)
            }
            if let detected = store.feedback.detectedMidi {
                let target = detected - store.transpose
                    - store.capoSimulation
                if let position = Fretboard.stringFret(track: track,
                                                       pitch: target) {
                    let displayFret = position.fret + store.capoSimulation
                    if displayFret <= metrics.frets {
                        let x = displayFret == 0
                            ? metrics.left + metrics.fretWidth / 2
                            : metrics.left + CGFloat(displayFret)
                                * metrics.fretWidth
                                + metrics.fretWidth / 2
                        let y = metrics.top
                            + CGFloat(position.string - 1)
                                * metrics.stringSpacing
                        context.fill(
                            Path(ellipseIn: CGRect(x: x - 5, y: y - 5,
                                                   width: 10, height: 10)),
                            with: .color(Theme.accentOrange))
                        context.stroke(
                            Path(ellipseIn: CGRect(x: x - 5, y: y - 5,
                                                   width: 10, height: 10)),
                            with: .color(Theme.text), lineWidth: 1)
                    }
                }
            }
        }
        if let flashPitch {
            context.draw(
                Text(PitchName.name(pitch: flashPitch, preferFlats: flat))
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.text),
                at: CGPoint(x: width - 30, y: 10), anchor: .center)
        }
    }

    private func handleFretboardTap(_ location: CGPoint, width: CGFloat,
                                    height: CGFloat) {
        guard let track = store.selectedTrack, !track.isPercussion else { return }
        let metrics = fretboardMetrics(width: width, height: height)
        guard metrics.stringSpacing > 0, metrics.fretWidth > 0,
              location.x.isFinite, location.y.isFinite else { return }
        let stringIndex = Int(((location.y - metrics.top)
                               / metrics.stringSpacing).rounded())
        guard stringIndex >= 0, stringIndex < track.tuning.count
        else { return }
        let fret = max(0, Int((location.x - metrics.left)
                              / metrics.fretWidth) - 1)
        let pitch = track.tuning[stringIndex] + track.capo + fret
        flashPitch = pitch + store.transpose
        if store.writeFromFretboard {
            store.writeNoteFromFretboard(string: stringIndex + 1,
                                         fret: fret, pitch: pitch)
        } else {
            store.previewPitch(pitch, string: stringIndex + 1, fret: fret)
        }
    }

    // MARK: Piano

    private func pianoCanvas(notes: [ActiveNote]) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            Canvas { context, _ in
                drawPiano(context: context, width: width,
                          height: height, notes: notes)
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                handlePianoTap(location, width: width, height: height)
            }
        }
    }

    /// Two and a half octaves centered so active pitches are visible.
    private func pianoRange(notes: [ActiveNote])
        -> (start: Int, end: Int) {
        let pitches = notes.map(\.pitch)
        let center = pitches.isEmpty ? 60
            : (pitches.min()! + pitches.max()!) / 2
        var start = center - 15
        start -= ((start % 12) + 12) % 12 // align to C
        let clamped = min(97, max(21, start))
        return (clamped, max(clamped + 11, min(108, clamped + 35)))
    }

    private func drawPiano(context: GraphicsContext, width: CGFloat,
                           height: CGFloat, notes: [ActiveNote]) {
        let range = pianoRange(notes: notes)
        let whitePitches = (range.start...range.end).filter {
            [0, 2, 4, 5, 7, 9, 11].contains((($0 % 12) + 12) % 12)
        }
        guard !whitePitches.isEmpty, width.isFinite, width > 0,
              height.isFinite, height > 0 else { return }
        let keyWidth = width / CGFloat(whitePitches.count)
        let activePitches = Set(notes.map {
            $0.pitch + store.transpose + store.capoSimulation
        })
        let expectedPitches = store.feedback.isEnabled
            ? Set(store.feedback.expectedNotes.map(\.pitch)) : []
        let detectedPitch = store.feedback.isEnabled
            ? store.feedback.detectedMidi : nil
        let flat = store.preferFlats
        var whiteIndex: [Int: Int] = [:]
        for (index, pitch) in whitePitches.enumerated() {
            whiteIndex[pitch] = index
            let rect = CGRect(x: CGFloat(index) * keyWidth + 0.5, y: 0,
                              width: max(0, keyWidth - 1),
                              height: max(0, height - 12))
            context.fill(
                Path(roundedRect: rect, cornerRadius: Theme.microRadius),
                with: .color(expectedPitches.contains(pitch)
                             ? Theme.playGreen
                             : activePitches.contains(pitch)
                                 ? Theme.accent
                                 : Theme.pianoWhiteKey))
            if detectedPitch == pitch {
                context.stroke(
                    Path(roundedRect: rect, cornerRadius: Theme.microRadius),
                    with: .color(Theme.accentOrange), lineWidth: 2)
            }
            if pitch % 12 == 0 {
                context.draw(
                    Text(PitchName.name(pitch: pitch, preferFlats: flat))
                        .font(.system(size: 8))
                        .foregroundColor(Theme.secondaryText),
                    at: CGPoint(x: rect.midX, y: height - 5),
                    anchor: .center)
            }
        }
        for pitch in range.start...range.end
        where [1, 3, 6, 8, 10].contains(((pitch % 12) + 12) % 12) {
            guard let nextWhite = whiteIndex[pitch + 1] else { continue }
            let x = CGFloat(nextWhite) * keyWidth - keyWidth * 0.32
            let rect = CGRect(x: x, y: 0, width: keyWidth * 0.64,
                              height: max(0, height - 12) * 0.62)
            context.fill(
                Path(roundedRect: rect, cornerRadius: Theme.microRadius),
                with: .color(expectedPitches.contains(pitch)
                             ? Theme.playGreen
                             : activePitches.contains(pitch)
                                 ? Theme.selection : Theme.pianoBlackKey))
            if detectedPitch == pitch {
                context.stroke(
                    Path(roundedRect: rect, cornerRadius: Theme.microRadius),
                    with: .color(Theme.accentOrange), lineWidth: 2)
            }
        }
        // Scale overlay dots on piano
        if store.scaleRoot >= 0 {
            let intervals = Set(store.scaleMode.intervals)
            for pitch in range.start...range.end {
                let degree = ((pitch - store.scaleRoot) % 12 + 12) % 12
                guard intervals.contains(degree),
                      let index = whiteIndex[pitch] else { continue }
                let x = CGFloat(index) * keyWidth + keyWidth / 2
                context.fill(
                    Path(ellipseIn: CGRect(x: x - 3, y: height - 22,
                                           width: 6, height: 6)),
                    with: .color(degree == 0 ? Theme.playGreen : Theme.accentOrange))
            }
        }
    }

    private func handlePianoTap(_ location: CGPoint, width: CGFloat,
                                height: CGFloat) {
        let range = pianoRange(notes: activeNotes)
        let whitePitches = (range.start...range.end).filter {
            [0, 2, 4, 5, 7, 9, 11].contains((($0 % 12) + 12) % 12)
        }
        guard !whitePitches.isEmpty, width.isFinite, width > 0,
              location.x.isFinite, location.y.isFinite else { return }
        let keyWidth = width / CGFloat(whitePitches.count)
        guard keyWidth > 0 else { return }
        // Black keys first (upper area)
        if location.y < (height - 12) * 0.62 {
            for pitch in range.start...range.end
            where [1, 3, 6, 8, 10].contains(((pitch % 12) + 12) % 12) {
                guard let nextIndex = whitePitches.firstIndex(of: pitch + 1)
                else { continue }
                let x = CGFloat(nextIndex) * keyWidth - keyWidth * 0.32
                if location.x >= x, location.x <= x + keyWidth * 0.64 {
                    previewPianoPitch(pitch)
                    return
                }
            }
        }
        let index = min(whitePitches.count - 1,
                        max(0, Int(location.x / keyWidth)))
        previewPianoPitch(whitePitches[index])
    }

    private func previewPianoPitch(_ pitch: Int) {
        flashPitch = pitch
        guard let track = store.selectedTrack,
              let position = Fretboard.stringFret(track: track, pitch: pitch)
        else {
            store.previewPitch(pitch, string: 1, fret: 0)
            return
        }
        if store.writeFromFretboard {
            store.writeNoteFromFretboard(string: position.string,
                                         fret: position.fret,
                                         pitch: pitch)
        } else {
            store.previewPitch(pitch, string: position.string,
                               fret: position.fret)
        }
    }
}

/// Chord fingering diagram. `frets` is highest string first, -1 muted.
struct ChordDiagramView: View {
    var frets: [Int]
    var baseFret: Int = 1

    var body: some View {
        Canvas { context, size in
            let strings = max(1, frets.count)
            // Rows adapt to the chord's span: a fixed 4 rows used to
            // silently drop finger dots beyond baseFret + 3.
            let highest = frets.max() ?? 0
            let rows = min(6, max(4, highest - max(1, baseFret) + 1))
            // Insets leave room for the base-fret number (two digits
            // at the left), open/muted marks (top) and finger dots
            // (r = 5.5) on the outer strings / bottom row — all of
            // which were clipped at the old 14/6 pt insets.
            let left: CGFloat = baseFret > 1 ? 20 : 12
            let top: CGFloat = 16
            let gridWidth = max(0, (size.width.isFinite
                ? size.width : 0) - left - 10)
            let gridHeight = max(0, (size.height.isFinite
                ? size.height : 0) - top - 10)
            let stringSpacing = strings > 1
                ? gridWidth / CGFloat(strings - 1) : gridWidth
            let rowHeight = gridHeight / CGFloat(rows)
            // Display low string on the left.
            let display = Array(frets.reversed())
            for index in 0..<strings {
                let x = left + CGFloat(index) * stringSpacing
                var path = Path()
                path.move(to: CGPoint(x: x, y: top))
                path.addLine(to: CGPoint(x: x, y: top + gridHeight))
                context.stroke(path, with: .color(Theme.tabLine),
                               lineWidth: 1)
                let fret = display[index]
                if fret < 0 {
                    context.draw(
                        Text("×").font(.system(size: 11, weight: .bold))
                            .foregroundColor(Theme.secondaryText),
                        at: CGPoint(x: x, y: top - 7), anchor: .center)
                } else if fret == 0 {
                    context.stroke(
                        Path(ellipseIn: CGRect(x: x - 3.5, y: top - 10.5,
                                               width: 7, height: 7)),
                        with: .color(Theme.secondaryText), lineWidth: 1.2)
                }
            }
            for row in 0...rows {
                let y = top + CGFloat(row) * rowHeight
                var path = Path()
                path.move(to: CGPoint(x: left, y: y))
                path.addLine(to: CGPoint(x: left + gridWidth, y: y))
                context.stroke(path,
                               with: .color(row == 0 && baseFret <= 1
                                            ? Theme.text : Theme.tabLine),
                               lineWidth: row == 0 && baseFret <= 1 ? 3 : 1)
            }
            if baseFret > 1 {
                context.draw(
                    Text("\(baseFret)")
                        .font(.system(size: 10, weight: .bold,
                                      design: .monospaced))
                        .foregroundColor(Theme.secondaryText),
                    at: CGPoint(x: left - 10, y: top + rowHeight / 2),
                    anchor: .center)
            }
            for (index, fret) in display.enumerated() where fret > 0 {
                let row = fret - max(1, baseFret)
                guard row >= 0, row < rows else { continue }
                let x = left + CGFloat(index) * stringSpacing
                let y = top + CGFloat(row) * rowHeight + rowHeight / 2
                context.fill(
                    Path(ellipseIn: CGRect(x: x - 5.5, y: y - 5.5,
                                           width: 11, height: 11)),
                    with: .color(Theme.accent))
            }
        }
    }
}
