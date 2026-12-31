import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct DataDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Bottom editor-area tabs (Logic-style): one panel at a time,
/// collapsible, instead of every control living on the main surface.
/// Directory document for stems export (one WAV per track).
struct FolderDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.folder] }
    static var writableContentTypes: [UTType] { [.folder] }
    var files: [(name: String, data: Data)] = []
    init(files: [(name: String, data: Data)] = []) { self.files = files }
    init(configuration: ReadConfiguration) throws { files = [] }
    func fileWrapper(configuration: WriteConfiguration) throws
        -> FileWrapper {
        var children: [String: FileWrapper] = [:]
        for file in files {
            let child = FileWrapper(regularFileWithContents: file.data)
            child.preferredFilename = file.name
            children[file.name] = child
        }
        return FileWrapper(directoryWithFileWrappers: children)
    }
}

/// Bottom panel tabs, unified: mixer / tone (sound source) /
/// instrument / edit / chords / settings. Tone and sound-source
/// options live here, not scattered in the inspector above;
/// scale + transpose/capo sit inside the chords tab.
enum BottomTab: String, CaseIterable {
    case mixer, tone, instrument, follow, edit, chords, settings
}

/// Logic-style layout:
/// - top two rows on an 8 pt grid: toolbar (file group | centered
///   LCD | language/settings), then transport row (play+loop | track |
///   metronome | speed | zoom & follow | view groups, score title
///   trailing)
/// - left track list (color bar / name / M / S / mini volume),
///   collapsible
/// - center score area with a collapsible fingering strip above it
/// - right inspector (selected track/note summary), collapsible,
///   sheet on narrow widths
/// - bottom tabbed panel (mixer / tone-source / instrument / edit /
///   chords / settings), collapsible and height-adjustable
/// Play/pause transport button. Observes playback directly so the
/// 15 Hz coarse publish redraws only this button, not ContentView.
private struct PlayTransportButton: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        Button {
            store.togglePlay()
        } label: {
            Image(systemName: playback.isPlaying
                  ? "pause.fill" : "play.fill")
                .font(Theme.controlLabel)
                .foregroundColor(!store.canPlayOrExport
                                 ? Theme.disabledText
                                 : playback.isPlaying
                                     ? Theme.playGreen : Theme.text)
                .frame(width: max(LayoutGrid.control, LayoutGrid.touchTarget),
                       height: max(LayoutGrid.control, LayoutGrid.touchTarget))
                .cornerRadius(Theme.controlRadius)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!store.canPlayOrExport)
        .accessibilityLabel(language.t(playback.isPlaying
                                       ? .pause : .play))
        .hoverTip(language.t(playback.isPlaying ? .tipPause : .tipPlay))
    }
}

/// "Rendering…" indicator in the score strip (playback-observing).
private struct RenderingIndicator: View {
    @ObservedObject var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        if playback.isRendering {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(language.t(.rendering))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(1)
            }
        }
    }
}

/// Current-lyric strip under the score (playback-observing, so the
/// lyric advancing does not invalidate the whole window).
private struct LyricStrip: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var playback: PlaybackController

    var body: some View {
        // Reading currentQuarter subscribes this strip to the coarse
        // publish; currentLyric itself is computed from it.
        let _ = playback.currentQuarter
        if !store.currentLyric.isEmpty {
            VStack(spacing: 0) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                Text(store.currentLyric)
                    .font(.callout)
                    .foregroundColor(Theme.lyric)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .background(Theme.panel)
            }
        }
    }
}

/// LCD display in the control bar. Observes playback directly so
/// the coarse 15 Hz position publish redraws only the LCD, not the
/// whole window (ContentView itself does not observe playback).
private struct LCDView: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore
    var compact: Bool

/// Playhead position when playing/paused, selection when stopped.
private var displayQuarter: Double {
    (playback.isPlaying || playback.currentQuarter > 0)
        ? playback.currentQuarter : store.selectionQuarter
}

private var displayMeasureIndex: Int {
    let raw = (playback.isPlaying
               || playback.currentQuarter > 0)
        ? playback.currentMeasure : store.selection.measureIndex
    return min(max(0, raw), max(0, store.score.measureCount - 1))
}

private var displayMeasure: Measure? {
    (store.selectedTrack ?? store.score.tracks.first)?
        .measures[safe: displayMeasureIndex]
}

private var barBeatText: String {
    let starts = store.measureStarts
    let start = starts[safe: displayMeasureIndex] ?? 0
    let denominator = max(1, displayMeasure?.timeSignatureDenominator ?? 4)
    let numerator = max(1, displayMeasure?.timeSignatureNumerator ?? 4)
    let beat = Int(((displayQuarter - start)
                    / (4.0 / Double(denominator))).rounded(.down)) + 1
    return "\(displayMeasureIndex + 1).\(min(numerator, max(1, beat)))"
}

private var effectiveTempo: Double {
    // Fixed tempo: the LCD shows the one tempo actually
    // playing, not the written tempo map it overrides.
    if store.fixedTempo { return store.score.tempo }
    return store.score.effectiveTempoMap
        .last(where: { $0.quarter <= displayQuarter + 0.001 })?.bpm
        ?? store.score.tempo
}

private var keySignatureText: String {
    let names = ["Cb", "Gb", "Db", "Ab", "Eb", "Bb", "F", "C",
                 "G", "D", "A", "E", "B", "F#", "C#"]
    let key = displayMeasure?.keySignature ?? 0
    return names[min(names.count - 1, max(0, key + 7))]
}

private func lcdCell(_ label: String, _ value: String,
                     width: CGFloat,
                     large: Bool = false) -> some View {
    VStack(spacing: 0) {
        Text(label)
            .font(Theme.metadata)
            .foregroundColor(Theme.lcdLabel)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        Text(value)
            .font((large ? Font.title3 : Font.headline)
                .weight(.semibold).monospacedDigit())
            .foregroundColor(Theme.lcdText)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
    .padding(.horizontal, LayoutGrid.gap)
    .frame(minWidth: width)
}

var body: some View {
    HStack(spacing: 0) {
        lcdCell(language.t(.barBeat), barBeatText, width: 56,
                large: true)
        lcdDivider
        lcdCell(language.t(.tempo),
                "\(Int(effectiveTempo.rounded())) BPM", width: 80)
        if !compact {
            lcdDivider
            lcdCell(language.t(.timeSignature),
                    "\(displayMeasure?.timeSignatureNumerator ?? 4)/"
                    + "\(displayMeasure?.timeSignatureDenominator ?? 4)",
                    width: 52)
            lcdDivider
            lcdCell(language.t(.keySignature), keySignatureText,
                    width: 48)
            lcdDivider
            lcdCell(language.t(.speed),
                    "\(Int((store.speed * 100).rounded()))%",
                    width: 52)
            lcdDivider
            lcdCell(language.t(.positionTime), positionText,
                    width: 112)
        }
    }
    .frame(height: 40)
    .background(Theme.lcdBackground)
    .cornerRadius(Theme.panelRadius)
    .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
        .stroke(Color.black.opacity(0.6), lineWidth: 1))
}

private var lcdDivider: some View {
    Rectangle().fill(Theme.lcdLabel.opacity(0.25))
        .frame(width: 1, height: 24)
}

private var positionText: String {
    let current = store.score.seconds(atQuarter: displayQuarter,
                                      speed: store.speed)
    let total = store.score.seconds(
        atQuarter: store.cachedTotalQuarters, speed: store.speed)
    func format(_ seconds: Double) -> String {
        let value = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
    return "\(format(current)) / \(format(total))"
}

}

struct ContentView: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore

    @State private var showImporter = false
    @State private var showLibraryImporter = false
    @State private var showLibrary = false
    @State private var showLibraryFilesImporter = false
    @State private var showLibraryFolderImporter = false
    @State private var showBackingImporter = false
    @State private var stemsDocument = FolderDocument()
    @State private var showStemsExporter = false
    @State private var isExporting = false
    @State private var pendingMusicXmlLosses: [MusicXMLLoss] = []
    @State private var showMusicXmlConfirm = false
    @State private var showTrackList = true
    @State private var showTuner = false
    @State private var showCommandPalette = false
    @State private var showInspector = true
    @State private var showInspectorSheet = false
    @State private var bottomTab: BottomTab = .mixer
    @State private var bottomPanelOpen = false
    @State private var bottomPanelHeight: CGFloat = 360
    @State private var bottomDragStartHeight: CGFloat? = nil
    @State private var exportDocument = DataDocument(data: Data())
    @State private var showExporter = false
    @State private var exportKind: ExportKind? = nil
    @State private var isDropTargeted = false
    @State private var retainedLibraryURL: URL? = nil
    @State private var lastDigitTime = Date.distantPast
    @State private var lastDigitValue: Int? = nil
    #if os(macOS)
    @State private var keyMonitor: Any? = nil
    #endif

    enum ExportKind {
        case gp, midi, wav, stems, pdfCurrent, pdfAll, musicXML
    }

    private var audioTypes: [UTType] {
        [.audio] + ["mp3", "wav", "m4a", "aac", "flac", "aiff"]
            .compactMap { UTType(filenameExtension: $0) }
    }

    private var scoreTypes: [UTType] {
        ["gp", "gpx", "gp5", "gp4", "gp3", "gtp", "gpif"].compactMap {
            UTType(filenameExtension: $0)
        } + [.data]
    }

    var body: some View {
        decoratedMainLayout
    }

    private var decoratedMainLayout: some View {
        mainLayoutWithImporters
        .sheet(isPresented: $showLibrary) {
            LibraryView(store: store,
                        onImportFiles: {
                            showLibrary = false
                            Task { @MainActor in
                                try? await Task.sleep(
                                    nanoseconds: 350_000_000)
                                showLibraryFilesImporter = true
                            }
                        },
                        onImportFolder: {
                            showLibrary = false
                            Task { @MainActor in
                                try? await Task.sleep(
                                    nanoseconds: 350_000_000)
                                showLibraryFolderImporter = true
                            }
                        })
                .environmentObject(language)
        }
        .confirmationDialog(
            language.t(.musicXmlLossTitle),
            isPresented: $showMusicXmlConfirm,
            titleVisibility: .visible) {
            Button(language.t(.exportAnyway)) { doExportMusicXml() }
            Button(language.t(.cancel), role: .cancel) {}
        } message: {
            Text(musicXmlLossMessage)
        }
        .sheet(isPresented: Binding(
            get: { store.feedback.showSettlement },
            set: { store.feedback.showSettlement = $0 })) {
            FeedbackSettlementView(store: store)
                .environmentObject(language)
        }
        .alert(language.t(.errorTitle),
               isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } })) {
            Button(language.t(.ok)) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .overlay(alignment: .bottom) { toastOverlay }
        .overlay { dropOverlay }
        .overlay {
            if showCommandPalette {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            showCommandPalette = false
                        }
                    CommandPaletteView(
                        commands: paletteCommands,
                        onClose: { showCommandPalette = false })
                        .environmentObject(language)
                        .padding(.top, 72)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .openScoreRequest)) { _ in showImporter = true }
        .onReceive(NotificationCenter.default.publisher(
            for: .saveGpRequest)) { _ in export(.gp) }
        .onReceive(NotificationCenter.default.publisher(
            for: .exportMidiRequest)) { _ in export(.midi) }
        .onReceive(NotificationCenter.default.publisher(
            for: .importBackingRequest)) { _ in
            showBackingImporter = true
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .keyboardKeyRequest)) { notification in
            if let key = notification.object as? String {
                handleKey(key)
            }
        }
        .onAppear {
            installKeyboardHandling()
            #if os(macOS)
            NSApp.appearance = NSAppearance(named: .darkAqua)
            #endif
        }
        .onDisappear { removeKeyboardHandling() }
        #if os(iOS)
        .background { iosKeyboardShortcuts }
        #endif
    }

    private var mainLayoutWithImporters: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1080
            VStack(spacing: 0) {
                topBars(width: geometry.size.width, wide: wide)
                if store.focusMode {
                    // Focus mode: score + transport only, panels and
                    // fingering strip hidden, screen kept awake.
                    TabCanvasView(store: store)
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity)
                        .overlay(alignment: .topTrailing) {
                            FeedbackHUD(store: store)
                                .padding(LayoutGrid.gap)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Button(language.t(.exitFocusMode)) {
                                store.focusMode = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .padding(LayoutGrid.mediumGap)
                        }
                } else {
                    banners
                    HStack(spacing: 0) {
                        if showTrackList {
                            trackList
                                .frame(width: 208)
                            verticalHairline
                        }
                        centerColumn
                        if showInspector, wide {
                            verticalHairline
                            inspectorView { showInspector = false }
                                .frame(width: 292)
                        }
                    }
                    bottomArea
                }
            }
            #if os(macOS)
            .frame(minWidth: 900, minHeight: 600)
            #endif
            .sheet(isPresented: $showInspectorSheet) {
                inspectorView { showInspectorSheet = false }
                    .frame(minWidth: 340, minHeight: 520)
                    .environmentObject(language)
            }
        }
        .background(Theme.background)
        .foregroundColor(Theme.text)
        // NOTE: multiple fileImporter/fileExporter modifiers on the same
        // view conflict in SwiftUI (panels fail to present), so each is
        // attached to its own invisible background view.
        .background(
            Color.clear
                .fileImporter(isPresented: $showImporter,
                              allowedContentTypes: scoreTypes) { result in
                    handleImport(result)
                }
        )
        .background(
            Color.clear
                .fileImporter(isPresented: $showLibraryImporter,
                              allowedContentTypes: [.folder]) { result in
                    handleLibraryImport(result)
                }
        )
        .background(
            Color.clear
                .fileImporter(isPresented: $showLibraryFilesImporter,
                              allowedContentTypes: scoreTypes,
                              allowsMultipleSelection: true) { result in
                    handleLibraryFilesImport(result)
                }
        )
        .background(
            Color.clear
                .fileImporter(isPresented: $showLibraryFolderImporter,
                              allowedContentTypes: [.folder]) { result in
                    switch result {
                    case .success(let url):
                        store.importToLibrary(urls: [url])
                    case .failure(let error):
                        store.errorMessage = error.localizedDescription
                    }
                }
        )
        .background(
            Color.clear
                .fileImporter(isPresented: $showBackingImporter,
                              allowedContentTypes: audioTypes) { result in
                    handleBackingImport(result)
                }
        )
        .background(
            Color.clear
                .fileExporter(isPresented: $showStemsExporter,
                              document: stemsDocument,
                              contentType: .folder,
                              defaultFilename: exportBaseName + "-stems") {
                    result in
                    switch result {
                    case .success:
                        store.toastMessage = language.t(.exportedStems)
                    case .failure(let error):
                        store.errorMessage = error.localizedDescription
                    }
                }
        )
        .background(
            Color.clear
                .fileExporter(isPresented: $showExporter,
                      document: exportDocument,
                      contentType: exportContentType,
                      defaultFilename: exportFilename) { result in
            let finishedKind = exportKind
            switch result {
            case .success:
                store.toastMessage = language.t(exportToastKey)
                if finishedKind == .gp {
                    store.isDirty = false
                    NotificationCenter.default.post(
                        name: .saveGpFinished,
                        object: NSNumber(value: true))
                }
            case .failure(let error):
                if finishedKind == .gp {
                    NotificationCenter.default.post(
                        name: .saveGpFinished,
                        object: NSNumber(value: false))
                }
                // Cancelling the panel is not an error (and, from
                // the close/quit prompt, it aborts the close).
                if (error as NSError).code != NSUserCancelledError {
                    store.errorMessage = error.localizedDescription
                }
            }
                    exportKind = nil
                }
        )
    }

    private var hairline: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1)
    }

    private var verticalHairline: some View {
        Rectangle().fill(Theme.hairline).frame(width: 1)
    }

    private var exportBaseName: String {
        let base = (store.fileName as NSString).deletingPathExtension
        return store.score.title.isEmpty ? base : store.score.title
    }

    private var exportFilename: String {
        let suffix: String
        switch exportKind {
        case .midi: suffix = ".mid"
        case .wav: suffix = ".wav"
        case .pdfCurrent, .pdfAll: suffix = ".pdf"
        case .musicXML: suffix = ".musicxml"
        default: suffix = ".gp"
        }
        return exportBaseName + suffix
    }

    private var exportContentType: UTType {
        switch exportKind {
        case .midi: return UTType(filenameExtension: "mid") ?? .data
        case .wav: return UTType(filenameExtension: "wav") ?? .audio
        case .pdfCurrent, .pdfAll: return .pdf
        case .musicXML:
            return UTType(filenameExtension: "musicxml") ?? .xml
        default: return UTType(filenameExtension: "gp") ?? .data
        }
    }

    private var exportToastKey: LKey {
        switch exportKind {
        case .midi: return .exportedMidi
        case .wav: return .exportedWav
        case .pdfCurrent, .pdfAll: return .exportedPdf
        case .musicXML: return .exportedMusicXml
        default: return .savedGp
        }
    }

    private var musicXmlLossMessage: String {
        if pendingMusicXmlLosses.isEmpty {
            return language.t(.musicXmlLossNone)
        }
        let lines = pendingMusicXmlLosses.map { loss -> String in
            switch loss {
            case .techniques: return "· " + language.t(.lossTechniques)
            case .bend: return "· " + language.t(.lossBend)
            case .programChanges:
                return "· " + language.t(.lossProgramChanges)
            case .capo: return "· " + language.t(.lossCapo)
            case .voices: return "· " + language.t(.lossVoices)
            case .chordDiagrams:
                return "· " + language.t(.lossChordDiagrams)
            case .tones: return "· " + language.t(.lossTones)
            case .drums: return "· " + language.t(.lossDrums)
            }
        }
        return language.t(.musicXmlLossIntro) + "\n"
            + lines.joined(separator: "\n")
    }

    /// Restart rendering after a live setting change (speed /
    /// focus track / fixed tempo) from the exact playhead:
    /// sync the coarse position first so the restart does not
    /// jump back up to 1/15 s. The store debounces, so calling
    /// this per slider tick is the live-speed path.
    private func restartForSettingChange() {
        store.playback.syncCoarsePositionForRestart()
        store.scheduleRestartIfPlaying()
    }

    private func setSpeedLive(_ value: Double) {
        store.speed = min(1.5, max(0.3, value))
        restartForSettingChange()
    }

    /// Cmd+K palette contents: transport, practice toggles,
    /// speed presets, track/section jumps and panel opens.
    /// Titles/subtitles are localized; keywords carry the
    /// other language + pinyin-ish aliases for search.
    private var paletteCommands: [PaletteCommand] {
        var commands: [PaletteCommand] = [
            PaletteCommand(
                id: "play-pause",
                title: language.t(.cmdPlayPause),
                icon: "playpause.fill",
                keywords: "play pause bofang zanting 播放 暂停") {
                store.togglePlay()
            },
            PaletteCommand(
                id: "stop", title: language.t(.cmdStop),
                icon: "stop.fill",
                keywords: "stop tingzhi 停止") {
                store.stopPlayback()
            },
            PaletteCommand(
                id: "go-start", title: language.t(.cmdGoToStart),
                icon: "backward.end.fill",
                keywords: "start beginning kaitou 开头") {
                store.stopPlayback()
                store.selection.measureIndex = 0
                store.selection.beatIndex = 0
            },
            PaletteCommand(
                id: "loop", title: language.t(.cmdToggleLoop),
                subtitle: store.loopEnabled
                    ? "\(store.loopStartMeasure + 1)–"
                        + "\(store.loopEndMeasure + 1)" : "",
                icon: "repeat",
                keywords: "loop xunhuan 循环") {
                store.loopEnabled.toggle()
                restartForSettingChange()
            },
            PaletteCommand(
                id: "metronome",
                title: language.t(.cmdToggleMetronome),
                icon: "music.note",
                keywords: "metronome click jiepaiqi 节拍器") {
                store.metronome.toggle()
                restartForSettingChange()
            },
            PaletteCommand(
                id: "count-in",
                title: language.t(.cmdToggleCountIn),
                icon: "timer",
                keywords: "count in yubeipai 预备拍") {
                store.countIn.toggle()
            },
            PaletteCommand(
                id: "focus-track",
                title: language.t(.cmdToggleFocus),
                subtitle: store.selectedTrack?.name ?? "",
                icon: "target",
                keywords: "focus track zhuanzhu 专注 轨道") {
                store.focusTrack.toggle()
                restartForSettingChange()
            },
            PaletteCommand(
                id: "fixed-tempo",
                title: language.t(.cmdToggleFixedTempo),
                icon: "lock.fill",
                keywords: "fixed tempo guding sudu 固定速度") {
                store.fixedTempo.toggle()
                restartForSettingChange()
            },
            PaletteCommand(
                id: "tuner", title: language.t(.cmdOpenTuner),
                icon: "tuningfork",
                keywords: "tuner tuning tiaoyin 调音器") {
                showTuner = true
            },
            PaletteCommand(
                id: "library", title: language.t(.cmdOpenLibrary),
                icon: "music.note.list",
                keywords: "library quku 曲库") {
                showLibrary = true
            },
            PaletteCommand(
                id: "open", title: language.t(.cmdOpenScore),
                icon: "folder",
                keywords: "open file dakai 打开") {
                showImporter = true
            },
            PaletteCommand(
                id: "undo", title: language.t(.cmdUndo),
                icon: "arrow.uturn.backward",
                keywords: "undo chexiao 撤销") { store.undo() },
            PaletteCommand(
                id: "redo", title: language.t(.cmdRedo),
                icon: "arrow.uturn.forward",
                keywords: "redo chongzuo 重做") { store.redo() },
        ]
        for preset in [0.5, 0.75, 1.0, 1.25] {
            commands.append(PaletteCommand(
                id: "speed-\(Int(preset * 100))",
                title: language.t(.cmdSpeedPreset)
                    + " \(Int(preset * 100))%",
                icon: "speedometer",
                keywords: "speed tempo sudu 速度 \(Int(preset * 100))") {
                setSpeedLive(preset)
            })
        }
        for (index, track) in store.score.tracks.enumerated() {
            commands.append(PaletteCommand(
                id: "track-\(index)",
                title: language.t(.cmdSelectTrack) + ": "
                    + (track.name.isEmpty ? "\(index + 1)"
                       : track.name),
                icon: "music.note",
                keywords: "track guidao 轨道 \(index + 1)") {
                store.selectedTrackIndex = index
                if store.focusTrack { restartForSettingChange() }
            })
        }
        for section in store.sections {
            commands.append(PaletteCommand(
                id: "section-\(section.measureIndex)-\(section.name)",
                title: language.t(.cmdJumpSection) + ": "
                    + section.name,
                subtitle: "\(section.measureIndex + 1)",
                icon: "bookmark",
                keywords: "section jump duanluo 段落") {
                store.jumpToSection(quarter: section.quarter)
            })
        }
        for tab in BottomTab.allCases {
            commands.append(PaletteCommand(
                id: "panel-\(tab.rawValue)",
                title: language.t(.cmdBottomPanel) + ": "
                    + bottomTabLabel(tab).label,
                icon: bottomTabLabel(tab).icon,
                keywords: "panel mianban 面板 \(tab.rawValue)") {
                bottomTab = tab
                bottomPanelOpen = true
            })
        }
        return commands
    }

    // MARK: - Top control bar

    private func chromeButton(systemName: String, label: String,
                              help: String? = nil,
                              isOn: Bool = false,
                              tint: Color? = nil,
                              disabled: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(Theme.controlLabel)
                .foregroundColor(disabled ? Theme.disabledText
                                 : (tint ?? (isOn ? Theme.text
                                                  : Theme.secondaryText)))
                .frame(width: max(LayoutGrid.control, LayoutGrid.touchTarget),
                       height: max(LayoutGrid.control, LayoutGrid.touchTarget))
                .background(isOn ? Theme.accentOrange.opacity(0.38)
                                 : Color.clear)
                .cornerRadius(Theme.controlRadius)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
        // Hover tooltip explaining the function (icon-only button).
        .hoverTip(help ?? label)
    }

    @ViewBuilder
    private var exportMenu: some View {
        #if os(macOS)
        Menu {
            Button(language.t(.saveGp)) { export(.gp) }
            Button(language.t(.exportMidi)) { export(.midi) }
            Divider()
            Button(language.t(.exportWav)) { export(.wav) }
            Button(language.t(.exportStems)) { export(.stems) }
            Divider()
            Button(language.t(.exportPdfCurrent)) { export(.pdfCurrent) }
            Button(language.t(.exportPdfAll)) { export(.pdfAll) }
            Button(language.t(.exportMusicXml)) { export(.musicXML) }
        } label: {
            exportMenuLabel
        }
        .menuStyle(.borderlessButton)
        .disabled(!store.canPlayOrExport || isExporting)
        .accessibilityLabel(language.t(.exportMenu))
        .hoverTip(language.t(.tipExport))
        #else
        Menu {
            Button(language.t(.saveGp)) { export(.gp) }
            Button(language.t(.exportMidi)) { export(.midi) }
            Divider()
            Button(language.t(.exportWav)) { export(.wav) }
            Button(language.t(.exportStems)) { export(.stems) }
            Divider()
            Button(language.t(.exportPdfCurrent)) { export(.pdfCurrent) }
            Button(language.t(.exportPdfAll)) { export(.pdfAll) }
            Button(language.t(.exportMusicXml)) { export(.musicXML) }
        } label: {
            exportMenuLabel
        }
        .disabled(!store.canPlayOrExport || isExporting)
        .accessibilityLabel(language.t(.exportMenu))
        .hoverTip(language.t(.tipExport))
        #endif
    }

    private var exportMenuLabel: some View {
        Image(systemName: "square.and.arrow.up")
            .font(Theme.controlLabel)
            .foregroundColor(store.canPlayOrExport
                             ? Theme.secondaryText
                             : Theme.disabledText)
            .frame(width: max(LayoutGrid.control, LayoutGrid.touchTarget),
                   height: max(LayoutGrid.control, LayoutGrid.touchTarget))
            .contentShape(Rectangle())
    }

    // MARK: Top two rows (toolbar + transport)

    /// Two stacked rows on the 8 pt grid, Logic/Guitar Pro style.
    /// Row 1: file group | LCD (centered by equal side groups) |
    /// language + settings. Row 2: play+loop | track | metronome | speed |
    /// zoom & follow | view, score title trailing. Every control is
    /// 32 pt tall; groups are separated by a hairline in a 16 pt
    /// slot. Below the width where row 2 fits (920, under the 900 pt
    /// macOS minimum only on iPad split view) it scrolls sideways
    /// instead of compressing or overlapping controls.
    private func topBars(width: CGFloat, wide: Bool) -> some View {
        VStack(spacing: 0) {
            toolbarRow(width: width, wide: wide)
            hairline
            if width >= 920 {
                transportRow(wide: wide, flexibleTitle: true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    transportRow(wide: wide, flexibleTitle: false)
                }
            }
            hairline
        }
        .background(Theme.controlBar)
    }

    private func toolbarRow(width: CGFloat, wide: Bool) -> some View {
        // Intrinsic widths: file 212 + full LCD ~405 + right cluster
        // ~370 + gaps/padding exceed the 900 pt minimum window, so
        // below 1120 the LCD compacts and the language menu drops
        // its text label. Side groups keep intrinsic width
        // (fixedSize) and the spacers absorb slack; a fixed frame
        // narrower than the content made SwiftUI compress the
        // borderless menus into each other (eye over globe).
        let compactLCD = width < 1120
        return HStack(spacing: LayoutGrid.gap) {
            fileGroup
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            LCDView(store: store, playback: store.playback,
                    compact: compactLCD)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            languageSettingsGroup(showLabel: width >= 1120,
                                  wide: wide)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, LayoutGrid.edge)
        .padding(.vertical, LayoutGrid.gap)
    }

    private var fileGroup: some View {
        HStack(spacing: LayoutGrid.tightGap) {
            chromeButton(systemName: "folder",
                         label: language.t(.openScore),
                         help: language.t(.tipOpenScore)) {
                showImporter = true
            }
            chromeButton(systemName: "music.note.list",
                         label: language.t(.library),
                         help: language.t(.tipLibrary)) {
                showLibrary = true
            }
            chromeButton(systemName: "arrow.uturn.backward",
                         label: language.t(.undo),
                         help: language.t(.tipUndo),
                         disabled: !store.canUndo) { store.undo() }
            chromeButton(systemName: "arrow.uturn.forward",
                         label: language.t(.redo),
                         help: language.t(.tipRedo),
                         disabled: !store.canRedo) { store.redo() }
            chromeButton(systemName: "square.and.arrow.down",
                         label: language.t(.saveGp),
                         help: language.t(.tipSaveScore),
                         disabled: !store.canPlayOrExport
                             || isExporting) { export(.gp) }
            exportMenu
        }
    }

    /// Top-right cluster: panel show/hide controls beside the
    /// language menu and settings, all in the toolbar row.
    private func languageSettingsGroup(showLabel: Bool,
                                       wide: Bool) -> some View {
        HStack(spacing: LayoutGrid.tightGap) {
            viewGroup(wide: wide)
            groupDivider
            languageMenu(showLabel: showLabel)
            chromeButton(systemName: "gearshape",
                         label: language.t(.settingsTab),
                         help: language.t(.tipTabSettings),
                         isOn: bottomPanelOpen && bottomTab == .settings) {
                bottomTab = .settings
                bottomPanelOpen = true
            }
        }
    }

    private var languageMenuLabel: String {
        switch language.selection {
        case .chinese: return language.t(.languageChinese)
        case .english: return language.t(.languageEnglish)
        case .system: return language.t(.languageSystem)
        }
    }

    private func languageMenu(showLabel: Bool) -> some View {
        Menu {
            ForEach(AppLanguage.allCases, id: \.self) { option in
                Button {
                    language.selection = option
                } label: {
                    let title = option == .chinese
                        ? language.t(.languageChinese)
                        : option == .english
                            ? language.t(.languageEnglish)
                            : language.t(.languageSystem)
                    if option == language.selection {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            HStack(spacing: LayoutGrid.tightGap) {
                Image(systemName: "globe")
                    .font(Theme.controlLabel)
                if showLabel {
                    Text(languageMenuLabel)
                        .font(Theme.controlLabelSmall)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
            }
            .foregroundColor(Theme.secondaryText)
            .padding(.horizontal, showLabel ? LayoutGrid.gap : 0)
            .frame(minWidth: showLabel ? 96 : LayoutGrid.control,
                   minHeight: max(LayoutGrid.control,
                                   LayoutGrid.touchTarget))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(language.t(.language))
        .hoverTip(language.t(.language))
    }

    private func transportRow(wide: Bool,
                              flexibleTitle: Bool) -> some View {
        HStack(spacing: 0) {
            playGroup
            groupDivider
            trackSelectMenu
            // Focus Track: hear only the selected track, the
            // rest dim in the track list. In the transport row
            // (not only the eye menu) so it is one click away
            // while practicing; applies during playback.
            chromeButton(systemName: "target",
                         label: language.t(.focusTrack),
                         help: language.t(.tipFocusTrack),
                         isOn: store.focusTrack) {
                store.focusTrack.toggle()
                restartForSettingChange()
            }
            groupDivider
            metronomeGroup
            groupDivider
            speedGroup
            groupDivider
            zoomFollowGroup
            Spacer(minLength: LayoutGrid.edge)
            RenderingIndicator(playback: store.playback)
            scoreTitleBlock
                .frame(minWidth: flexibleTitle ? 0 : 160,
                       maxWidth: flexibleTitle ? 260 : 160,
                       alignment: .leading)
                .padding(.leading, LayoutGrid.gap)
        }
        .padding(.horizontal, LayoutGrid.edge)
        .padding(.vertical, LayoutGrid.gap)
    }

    /// Hairline centered in a 16 pt slot between control groups.
    private var groupDivider: some View {
        Rectangle().fill(Theme.hairline)
            .frame(width: 1, height: LayoutGrid.smallControl)
            .frame(width: LayoutGrid.groupGap)
    }

    private var playGroup: some View {
        HStack(spacing: LayoutGrid.tightGap) {
            chromeButton(systemName: "backward.end.fill",
                         label: language.t(.goToStart),
                         help: language.t(.tipGoToStart)) {
                store.stopPlayback()
                store.selection.measureIndex = 0
                store.selection.beatIndex = 0
            }
            PlayTransportButton(store: store, playback: store.playback)
            chromeButton(systemName: "stop.fill",
                         label: language.t(.stop),
                         help: language.t(.tipStop)) {
                store.stopPlayback()
            }
            chromeButton(systemName: "play.circle",
                         label: language.t(.playFromSelection),
                         help: language.t(.tipPlayFromSelection),
                         disabled: !store.canPlayOrExport) {
                store.playFromSelection()
            }
            // Loop lives in the transport group with play/stop
            // (Logic/GP transport bar convention).
            chromeButton(systemName: "repeat",
                         label: language.t(.loop),
                         help: language.t(.tipLoop),
                         isOn: store.loopEnabled) {
                store.loopEnabled.toggle()
                store.scheduleRestartIfPlaying()
            }
            if store.loopEnabled {
                Text("\(store.loopStartMeasure + 1)–\(store.loopEndMeasure + 1)")
                    .font(Theme.controlLabelSmall.monospacedDigit())
                    .foregroundColor(Theme.accentOrange)
                chromeButton(systemName: "xmark",
                             label: language.t(.clearLoop),
                             help: language.t(.tipClearLoop),
                             isOn: false) {
                    store.clearLoop()
                }
            }
        }
    }

    /// Current-track selector, always in the transport row (not
    /// buried in the track list): score, fingering, tone and the
    /// right inspector's plugin chain follow the selection.
    private var trackSelectMenu: some View {
        Menu {
            ForEach(Array(store.score.tracks.enumerated()),
                    id: \.offset) { index, track in
                Button {
                    store.selectedTrackIndex = index
                    // Focus follows the selection audibly.
                    if store.focusTrack {
                        restartForSettingChange()
                    }
                } label: {
                    if index == store.selectedTrackIndex {
                        Label(track.name.isEmpty
                              ? "\(index + 1)" : track.name,
                              systemImage: "checkmark")
                    } else {
                        Text(track.name.isEmpty
                             ? "\(index + 1)" : track.name)
                    }
                }
            }
        } label: {
            HStack(spacing: LayoutGrid.tightGap) {
                Image(systemName: "music.note.list")
                    .font(Theme.controlLabel)
                Text(store.selectedTrack?.name.isEmpty == false
                     ? store.selectedTrack!.name
                     : "\(store.selectedTrackIndex + 1)")
                    .font(Theme.controlLabelSmall)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
            }
            .foregroundColor(Theme.secondaryText)
            .padding(.horizontal, LayoutGrid.gap)
            .frame(width: 104, height: LayoutGrid.control,
                   alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(language.t(.selectedTrack))
        .hoverTip(language.t(.tipTrackSelect))
    }

    private var metronomeGroup: some View {
        HStack(spacing: LayoutGrid.tightGap) {
            chromeButton(systemName: "music.note",
                         label: language.t(.metronome),
                         help: language.t(.tipMetronome),
                         isOn: store.metronome) {
                store.metronome.toggle()
                store.scheduleRestartIfPlaying()
            }
            chromeButton(systemName: "timer",
                         label: language.t(.countIn),
                         help: language.t(.tipCountIn),
                         isOn: store.countIn) {
                store.countIn.toggle()
            }
            // Tuner popover (GP/Logic-style floating tuner): the
            // switch lives in the transport row, not buried in
            // the instrument panel.
            chromeButton(systemName: "tuningfork",
                         label: language.t(.tuner),
                         help: language.t(.tipTuner),
                         isOn: showTuner) {
                showTuner.toggle()
            }
            .popover(isPresented: $showTuner,
                     arrowEdge: .bottom) {
                TunerPopoverView(store: store, live: store.live)
            }
        }
    }

    /// Speed slider; tapping the value resets to 100%. Same binding
    /// and restart-on-commit as the practice panel's slider.
    private var speedGroup: some View {
        HStack(spacing: LayoutGrid.tightGap) {
            Text(language.t(.speed))
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 28, alignment: .leading)
            // Live speed: every drag tick restarts rendering
            // (debounced 120 ms in the store) from the exact
            // playhead, instead of waiting for release.
            Slider(value: Binding(
                get: { store.speed },
                set: { setSpeedLive($0) }), in: 0.3...1.5)
            .controlSize(.small)
            .frame(width: 56, height: LayoutGrid.control)
            .accessibilityLabel(language.t(.speed))
            .hoverTip(language.t(.liveSpeedHint))
            valueResetButton(
                text: "\(Int((store.speed * 100).rounded()))%",
                label: language.t(.speed)) {
                setSpeedLive(1.0)
            }
            .numericEntry(value: Binding(
                get: { store.speed },
                set: { setSpeedLive($0) }),
                          range: 0.3...1.5,
                          format: "%.0f", scale: 100,
                          directRightClick: false)
            // Fixed tempo lock beside speed: ignore written
            // tempo changes; applies during playback.
            chromeButton(systemName: store.fixedTempo
                         ? "lock.fill" : "lock.open",
                         label: language.t(.fixedTempo),
                         help: language.t(.tipFixedTempo),
                         isOn: store.fixedTempo) {
                store.fixedTempo.toggle()
                restartForSettingChange()
            }
        }
    }

    private var zoomFollowGroup: some View {
        HStack(spacing: LayoutGrid.tightGap) {
            Text(language.t(.zoom))
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 28, alignment: .leading)
            Slider(value: $store.zoom, in: 0.5...2.5)
                .controlSize(.small)
                .frame(width: 64, height: LayoutGrid.control)
                .accessibilityLabel(language.t(.zoom))
            valueResetButton(
                text: "\(Int((store.zoom * 100).rounded()))%",
                label: language.t(.zoom)) {
                store.zoom = 1.0
            }
            .numericEntry(value: $store.zoom, range: 0.5...2.5,
                          format: "%.0f", scale: 100,
                          directRightClick: false)
            chromeButton(systemName: "location",
                         label: language.t(.follow),
                         isOn: store.followPlayback) {
                store.followPlayback.toggle()
            }
            // Play-along judging toggle beside zoom, bound to the
            // same feedback.isEnabled as the Play Along tab switch.
            chromeButton(systemName: "scope",
                         label: language.t(.followTab),
                         help: language.t(.tipTabFollow),
                         isOn: store.feedback.isEnabled) {
                store.feedback.isEnabled.toggle()
            }
        }
    }

    private func valueResetButton(text: String, label: String,
                                  action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            Text(text)
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .frame(width: 40, height: LayoutGrid.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .hoverTip(label)
    }

    private func viewGroup(wide: Bool) -> some View {
        HStack(spacing: LayoutGrid.tightGap) {
            chromeButton(systemName: "sidebar.left",
                         label: language.t(.trackList),
                         help: language.t(.tipTrackList),
                         isOn: showTrackList) { showTrackList.toggle() }
            chromeButton(systemName: "guitars",
                         label: language.t(.fingeringArea),
                         help: language.t(.tipFingering),
                         isOn: !store.fretboardCollapsed) {
                store.fretboardCollapsed.toggle()
            }
            chromeButton(systemName: "slider.horizontal.3",
                         label: language.t(.bottomPanel),
                         help: language.t(.tipBottomPanel),
                         isOn: bottomPanelOpen) {
                bottomPanelOpen.toggle()
            }
            chromeButton(systemName: "viewfinder",
                         label: language.t(.focusMode),
                         help: language.t(.tipFocusMode),
                         isOn: store.focusMode) {
                store.focusMode.toggle()
            }
            chromeButton(systemName: "sidebar.right",
                         label: language.t(.inspector),
                         help: language.t(.tipInspector),
                         isOn: showInspector && wide) {
                if wide {
                    showInspector.toggle()
                } else {
                    showInspectorSheet = true
                }
            }
            displayOptionsMenu
        }
    }

    /// Staff / focus-track / horizontal-scroll toggles and the
    /// cursor mode, formerly scattered switches in the score strip,
    /// now one menu at the end of the view group. Same bindings.
    private var displayOptionsMenu: some View {
        Menu {
            Toggle(language.t(.staff), isOn: $store.showStaff)
            Toggle(language.t(.focusTrack), isOn: Binding(
                get: { store.focusTrack },
                set: { value in
                    store.focusTrack = value
                    restartForSettingChange()
                }))
            Button(language.t(.commandPalette) + " ⌘K") {
                showCommandPalette = true
            }
            Toggle(language.t(.horizontalScroll),
                   isOn: $store.horizontalScroll)
            Divider()
            Picker(language.t(.cursorMode),
                   selection: $store.cursorMode) {
                Text(language.t(.cursorBeatLine))
                    .tag(CursorMode.beatLine)
                Text(language.t(.cursorMeasureHighlight))
                    .tag(CursorMode.measureHighlight)
                Text(language.t(.cursorScrollOnly))
                    .tag(CursorMode.scrollOnly)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "eye")
                .font(Theme.controlLabel)
                .foregroundColor(Theme.secondaryText)
                .frame(width: max(LayoutGrid.control, LayoutGrid.touchTarget),
                       height: max(LayoutGrid.control, LayoutGrid.touchTarget))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(language.t(.displayOptions))
        .hoverTip(language.t(.displayOptions))
    }

    /// Score title/artist/file, formerly the score strip's left
    /// block; truncates instead of pushing the transport groups.
    private var scoreTitleBlock: some View {
        let title = store.score.title.isEmpty
            ? language.t(.untitled) : store.score.title
        let subtitle = [store.score.artist, store.fileName]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                    .truncationMode(.tail)
                if store.isDirty {
                    Circle().fill(Theme.chord)
                        .frame(width: 7, height: 7)
                }
            }
            Text(subtitle)
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(height: LayoutGrid.control, alignment: .leading)
        .hoverTip(subtitle.isEmpty ? title : title + " · " + subtitle)
    }

    // MARK: - Banners

    @ViewBuilder
    private var banners: some View {
        if store.score.isPartiallyDecoded {
            banner(language.t(.partialBanner))
        } else if store.totalNoteCount == 0 {
            banner(language.t(.emptyScoreBanner))
        }
        if store.selectedTrack != nil,
           (store.trackNoteCounts[safe: store.selectedTrackIndex] ?? 0) > 0,
           (store.trackActiveFractions[safe: store.selectedTrackIndex] ?? 1) < 0.15,
           store.score.measureCount >= 16 {
            banner(language.t(.sparseTrackWarning))
        }
    }

    private func banner(_ text: String) -> some View {
        let amber = Theme.warningAmber
        return Text(text)
            .font(Theme.controlLabelSmall)
            .foregroundColor(amber)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LayoutGrid.mediumGap)
            .padding(.vertical, 5)
            .background(amber.opacity(0.12))
    }

    // MARK: - Track list (left)

    private var trackList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.t(.tracksShort))
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.secondaryText)
                Spacer()
                Text("\(store.score.tracks.count)")
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
            }
            .padding(.horizontal, LayoutGrid.mediumGap)
            .frame(minHeight: max(LayoutGrid.control,
                                   LayoutGrid.touchTarget))
            .background(Theme.controlBar)
            hairline
            ScrollView {
                VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
                    ForEach(Array(store.score.tracks.enumerated()),
                            id: \.offset) { index, track in
                        trackRow(index: index, track: track)
                    }
                    if !store.sections.isEmpty {
                        sectionHeader(language.t(.sectionJump))
                        ForEach(Array(store.sections.enumerated()),
                                id: \.offset) { _, section in
                            Button {
                                store.jumpToSection(quarter: section.quarter)
                            } label: {
                                HStack {
                                    Text(section.name)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .hoverTip(section.name)
                                    Spacer()
                                    Text("\(section.measureIndex + 1)")
                                        .font(Theme.controlLabelSmall.monospacedDigit())
                                        .foregroundColor(Theme.secondaryText)
                                }
                                .font(Theme.controlLabelSmall)
                                .foregroundColor(Theme.text)
                                .padding(.horizontal, LayoutGrid.gap)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    sectionHeader(language.t(.scoreInfo))
                    VStack(spacing: 3) {
                        infoRow(language.t(.title),
                                store.score.title.isEmpty
                                    ? language.t(.untitled)
                                    : store.score.title)
                        if !store.score.artist.isEmpty {
                            infoRow(language.t(.artist), store.score.artist)
                        }
                        infoRow(language.t(.tempo),
                                "\(Int(store.score.tempo.rounded())) BPM")
                        infoRow(language.t(.measures),
                                "\(store.score.measureCount)")
                        infoRow(language.t(.source),
                                language.sourceLabel(store.score.sourceFormat))
                        infoRow(language.t(.file), store.fileName)
                        Button(language.t(.loadDemo)) { store.newDemo() }
                            .buttonStyle(.bordered)
                            .tint(Theme.secondaryText)
                            .font(Theme.controlLabelSmall)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    .padding(.horizontal, LayoutGrid.gap)
                }
                .padding(LayoutGrid.gap)
            }
        }
        .background(Theme.controlBar)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Theme.sectionHeader)
            .foregroundColor(Theme.secondaryText)
            .padding(.horizontal, LayoutGrid.gap)
            .padding(.top, LayoutGrid.mediumGap)
            .padding(.bottom, 4)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 8)
            Text(value)
                .lineLimit(1)
                .truncationMode(.tail)
                .hoverTip(value)
        }
        .font(Theme.controlLabelSmall)
    }

    private func trackRow(index: Int, track: Track) -> some View {
        let selected = index == store.selectedTrackIndex
        // Focus highlight: the focused track stays full
        // strength with an orange outline; every other track
        // dims so the ear/eye target is unmistakable.
        let focused = store.focusTrack && selected
        let dimmed = store.focusTrack && !selected
        return HStack(spacing: LayoutGrid.gap) {
            RoundedRectangle(cornerRadius: Theme.microRadius)
                .fill(Theme.trackColor(index))
                .frame(width: 4)
            VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
                HStack(spacing: LayoutGrid.tightGap) {
                    Text(track.name.isEmpty ? "\(index + 1)" : track.name)
                        .font(.callout.weight(selected ? .semibold
                                                      : .regular))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    MSButton(label: "M",
                             isOn: store.mutedTracks.contains(index),
                             onColor: Theme.muteRed,
                             accessibility: language.t(.mute),
                             help: language.t(.tipMute)) {
                        store.toggleMute(trackIndex: index)
                    }
                    MSButton(label: "S",
                             isOn: store.soloTracks.contains(index),
                             onColor: Theme.soloAmber,
                             accessibility: language.t(.solo),
                             help: language.t(.tipSolo)) {
                        store.toggleSolo(trackIndex: index)
                    }
                    MSButton(label: "F",
                             isOn: focused,
                             onColor: Theme.accentOrange,
                             accessibility: language.t(.focusTrack),
                             help: language.t(.tipFocusTrack),
                             width: 24) {
                        if focused {
                            store.focusTrack = false
                        } else {
                            store.selectedTrackIndex = index
                            store.focusTrack = true
                        }
                        restartForSettingChange()
                    }
                }
                Text(language.t(store.tone(for: index).kind.localizationKey)
                     + " · \(store.trackNoteCounts[safe: index] ?? 0)")
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(1)
                IsolatedVolumeSlider(
                    value: store.effectiveTrackVolume(
                        trackIndex: index),
                    range: 0...1.2,
                    onChange: {
                        store.setTrackVolume($0, trackIndex: index)
                    },
                    onCommit: {
                        store.commitTrackVolume(trackIndex: index)
                    })
                    .controlSize(.mini)
                    .numericEntry(value: Binding(
                        get: { store.effectiveTrackVolume(
                            trackIndex: index) },
                        set: { store.setTrackVolume(
                            $0, trackIndex: index) }),
                        range: 0...1.2, format: "%.0f", scale: 100,
                        directRightClick: false,
                        onCommit: {
                        store.commitTrackVolume(trackIndex: index)
                    })
            }
        }
        .padding(.horizontal, LayoutGrid.gap)
        .padding(.vertical, LayoutGrid.gap)
        .background(selected ? Theme.accentOrange.opacity(0.30)
                             : Color.clear)
        .cornerRadius(Theme.panelRadius)
        .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
            .stroke(focused ? Theme.accentOrange : Color.clear,
                    lineWidth: 2))
        .opacity(dimmed ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectedTrackIndex = index
            if store.focusTrack { restartForSettingChange() }
        }
    }

    // MARK: - Center score column

    private var centerColumn: some View {
        VStack(spacing: 0) {
            FingerboardView(store: store)
            hairline
            TabCanvasView(store: store)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    FeedbackHUD(store: store)
                        .padding(LayoutGrid.gap)
                }
                .overlay(alignment: .topLeading) {
                    if store.focusTrack {
                        Button {
                            store.focusTrack = false
                            restartForSettingChange()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "target")
                                Text(language.t(.focusTrackOn)
                                     + ": "
                                     + (store.selectedTrack?.name
                                        ?? ""))
                                    .lineLimit(1)
                            }
                            .font(Theme.controlLabelSmall.bold())
                            .foregroundColor(Theme.onAccent)
                            .padding(.horizontal, LayoutGrid.gap)
                            .padding(.vertical, 4)
                            .background(Theme.accentOrange)
                            .cornerRadius(Theme.controlRadius)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(language.t(.focusTrack))
                        .hoverTip(language.t(.tipFocusTrack))
                        .padding(LayoutGrid.gap)
                    }
                }
            LyricStrip(store: store, playback: store.playback)
        }
        .background(Theme.background)
    }

    // MARK: - Inspector (right)

    private func inspectorView(close: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.t(.inspector))
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.secondaryText)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(Theme.metadata.bold())
                        .foregroundColor(Theme.secondaryText)
                        .frame(width: max(22, LayoutGrid.touchTarget),
                               height: max(20, LayoutGrid.touchTarget))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.t(.collapse))
                .hoverTip(language.t(.tipCloseInspector))
            }
            .padding(.horizontal, LayoutGrid.mediumGap)
            .frame(minHeight: max(LayoutGrid.control,
                                   LayoutGrid.touchTarget))
            .background(Theme.controlBar)
            hairline
            // Selected-track summary + plugin sections:
            // single track channel (Instrument + Insert FX,
            // follows selection) separate from Master Bus and
            // Monitor Channel inserts; bypass / open UI /
            // remove / latency / PDC per slot. Tone options
            // stay in the bottom panel's Tone (Source) tab.
            ScrollView {
                VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                    // Library above, plugins below, one scroll.
                    inspectorSummary
                        .panelCard()
                    sectionHeader(language.t(.library))
                    LibraryPanelView(store: store)
                    sectionHeader(language.t(.pluginTab))
                    PluginPanelSection(store: store)
                    Text(language.t(.toneInBottomHint))
                        .font(Theme.hint)
                        .foregroundColor(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, LayoutGrid.mediumGap)
                .padding(.vertical, LayoutGrid.gap)
            }
        }
        .background(Theme.controlBar)
    }

    private var inspectorSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(language.t(.selectedTrack))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
            if let track = store.selectedTrack {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: Theme.microRadius)
                        .fill(Theme.trackColor(store.selectedTrackIndex))
                        .frame(width: 4, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.name.isEmpty
                             ? "\(store.selectedTrackIndex + 1)"
                             : track.name)
                            .font(.subheadline.bold())
                            .lineLimit(1)
                        Text(language.t(
                                store.tone(for: store.selectedTrackIndex)
                                    .kind.localizationKey)
                             + " · \(store.trackNoteCounts[safe: store.selectedTrackIndex] ?? 0)")
                            .font(Theme.metadata)
                            .foregroundColor(Theme.secondaryText)
                    }
                }
                if !track.isPercussion {
                    HStack(spacing: 6) {
                        Text(language.t(.tuning))
                            .foregroundColor(Theme.secondaryText)
                        Text(track.tuning.map {
                            PitchName.name(
                                pitch: $0 + track.capo,
                                preferFlats: store.preferFlats)
                        }.joined(separator: " "))
                            .font(Theme.controlLabelSmall.monospaced())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .font(Theme.controlLabelSmall)
                }
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            Text(language.t(.selectedNote))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
            if let note = store.selectedNote {
                Text(language.stringFretLabel(string: note.string,
                                              fret: note.fret)
                     + " · "
                     + language.selectionLabel(
                        measure: store.selection.measureIndex + 1,
                        beat: store.selection.beatIndex + 1))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.selection)
            } else {
                Text(language.t(.noneLabel))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(LayoutGrid.mediumGap)
    }

    // MARK: - Bottom panel

    private var bottomArea: some View {
        VStack(spacing: 0) {
            if bottomPanelOpen {
                dragHandle
            }
            hairline
            bottomTabBar
            if bottomPanelOpen {
                hairline
                bottomContent
                    .frame(height: bottomPanelHeight)
            }
        }
        .background(Theme.controlBar)
    }

    private var dragHandle: some View {
        Capsule()
            .fill(Theme.faderFill)
            .frame(width: 40, height: 4)
            .frame(maxWidth: .infinity)
            .frame(height: LayoutGrid.gap)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { gesture in
                    if bottomDragStartHeight == nil {
                        bottomDragStartHeight = bottomPanelHeight
                    }
                    let start = bottomDragStartHeight ?? bottomPanelHeight
                    bottomPanelHeight = min(
                        480, max(190, start - gesture.translation.height))
                }
                .onEnded { _ in bottomDragStartHeight = nil })
    }

    private func bottomTabLabel(_ tab: BottomTab)
        -> (label: String, icon: String, tip: String) {
        switch tab {
        case .mixer:
            return (language.t(.mixer), "slider.horizontal.3",
                    language.t(.tipTabMixer))
        case .tone:
            return (language.t(.toneSourceTab), "speaker.wave.2",
                    language.t(.tipTabTone))
        case .instrument:
            return (language.t(.liveTab), "waveform",
                    language.t(.tipTabPractice))
        case .follow:
            return (language.t(.followTab), "target",
                    language.t(.tipTabFollow))
        case .edit:
            return (language.t(.editTab), "square.and.pencil",
                    language.t(.tipTabEdit))
        case .chords:
            return (language.t(.chordsTab), "guitars",
                    language.t(.tipTabChords))
        case .settings:
            return (language.t(.settingsTab), "gearshape",
                    language.t(.tipTabSettings))
        }
    }

    private var bottomTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 2) {
            ForEach(BottomTab.allCases, id: \.self) { tab in
                let (label, icon, tip) = bottomTabLabel(tab)
                let active = bottomTab == tab && bottomPanelOpen
                Button {
                    if bottomTab == tab {
                        bottomPanelOpen.toggle()
                    } else {
                        bottomTab = tab
                        bottomPanelOpen = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon)
                            .font(Theme.controlLabelSmall)
                        Text(label)
                            .font(Theme.controlLabelSmall.weight(active ? .semibold
                                                         : .regular))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundColor(active ? Theme.text
                                            : Theme.secondaryText)
                    .padding(.horizontal, LayoutGrid.mediumGap)
                    .frame(minHeight: max(LayoutGrid.control,
                                   LayoutGrid.touchTarget))
                    .background(active ? Theme.panelAlt : Color.clear)
                    .cornerRadius(Theme.controlRadius)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .hoverTip(tip)
            }
            Spacer()
            chromeButton(systemName: bottomPanelOpen
                         ? "chevron.down" : "chevron.up",
                         label: language.t(.bottomPanel),
                         help: language.t(bottomPanelOpen
                                          ? .tipCollapsePanel
                                          : .tipExpandPanel)) {
                bottomPanelOpen.toggle()
            }
        }
        .padding(.horizontal, LayoutGrid.gap)
        .padding(.vertical, LayoutGrid.tightGap)
        }
    }

    @ViewBuilder
    private var bottomContent: some View {
        switch bottomTab {
        case .mixer:
            MixerPanel(store: store)
        case .tone:
            TonePanel(store: store) { showLibraryImporter = true }
        case .instrument:
            PracticePanel(store: store, live: store.live)
        case .follow:
            FollowPanel(store: store, live: store.live)
        case .edit:
            EditPanel(store: store)
        case .chords:
            // Chords + scale/transpose share one tab.
            HStack(spacing: 0) {
                ChordPanel(store: store)
                    .frame(maxWidth: .infinity)
                verticalHairline
                ScalePanel(store: store)
                    .frame(width: 340)
            }
        case .settings:
            SettingsPanel(store: store)
        }
    }

    // MARK: - Overlays

    private var toastOverlay: some View {
        Group {
            if let toast = store.toastMessage {
                Text(toast)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(maxWidth: 520)
                    .padding(.horizontal, 14)
                    .padding(.vertical, LayoutGrid.gap)
                    .background(Theme.panelAlt)
                    .cornerRadius(Theme.panelRadius)
                    .overlay(RoundedRectangle(
                        cornerRadius: Theme.panelRadius)
                        .stroke(Theme.hairline, lineWidth: 1))
                    .shadow(radius: 6)
                    .padding(.bottom, bottomPanelOpen
                             ? bottomPanelHeight + 52 : 52)
                    .onAppear {
                        Task { @MainActor in
                            try? await Task.sleep(
                                nanoseconds: 2_600_000_000)
                            if store.toastMessage == toast {
                                store.toastMessage = nil
                            }
                        }
                    }
            }
        }
    }

    private var dropOverlay: some View {
        Group {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: Theme.overlayRadius)
                    .stroke(Theme.accentOrange, lineWidth: 3)
                    .background(Theme.accentOrange.opacity(0.08))
                    .overlay {
                        Text(language.t(.dropHint))
                            .font(.headline)
                            .foregroundColor(Theme.selection)
                    }
                    .padding(LayoutGrid.edge)
            }
        }
    }

    // MARK: File actions

    private func audioSettings() -> ExportService.AudioSettings {
        ExportService.AudioSettings(
            score: store.score, tones: store.tones,
            mutedTracks: store.mutedTracks, soloTracks: store.soloTracks,
            focusTrack: store.focusTrack ? store.selectedTrackIndex : nil,
            transpose: store.transpose,
            capoSimulation: store.capoSimulation,
            speed: store.speed, synthMuted: store.synthMuted,
            expandRepeats: true, usePracticeSpeed: false,
            a4Reference: store.live.a4Reference)
    }

    private func export(_ kind: ExportKind) {
        guard store.canPlayOrExport, !isExporting else {
            // The close/quit prompt waits on saveGpFinished;
            // never leave it hanging when no panel will appear.
            if kind == .gp {
                NotificationCenter.default.post(
                    name: .saveGpFinished,
                    object: NSNumber(value: false))
            }
            return
        }
        switch kind {
        case .gp:
            // Another export panel is already up; don't hijack it
            // (its completion would report the wrong kind).
            guard !showExporter else {
                NotificationCenter.default.post(
                    name: .saveGpFinished,
                    object: NSNumber(value: false))
                return
            }
            exportKind = kind
            exportDocument = DataDocument(
                data: ScoreIO.gpData(for: store.score))
            showExporter = true
        case .midi:
            exportKind = kind
            exportDocument = DataDocument(data: ScoreIO.midiData(
                for: store.score, transpose: store.transpose,
                capoSimulation: store.capoSimulation,
                expandRepeats: true))
            showExporter = true
        case .musicXML:
            pendingMusicXmlLosses = MusicXMLWriter.losses(
                for: store.score)
            if pendingMusicXmlLosses.isEmpty {
                doExportMusicXml()
            } else {
                showMusicXmlConfirm = true
            }
        case .wav:
            isExporting = true
            store.toastMessage = language.t(.exportingAudio)
            let settings = audioSettings()
            let samples = store.samples
            Task.detached(priority: .userInitiated) {
                let data = ExportService.wavData(
                    settings: settings, sampleProvider: samples)
                await MainActor.run {
                    isExporting = false
                    guard !data.isEmpty else { return }
                    exportKind = .wav
                    exportDocument = DataDocument(data: data)
                    showExporter = true
                }
            }
        case .stems:
            isExporting = true
            store.toastMessage = language.t(.exportingAudio)
            let settings = audioSettings()
            let samples = store.samples
            Task.detached(priority: .userInitiated) {
                let files = ExportService.stems(
                    settings: settings, sampleProvider: samples)
                await MainActor.run {
                    isExporting = false
                    guard !files.isEmpty else { return }
                    stemsDocument = FolderDocument(files: files)
                    showStemsExporter = true
                }
            }
        case .pdfCurrent, .pdfAll:
            isExporting = true
            let score = store.score
            let timeline = store.chordTimeline
            let showChords = store.showChords
            let indexes = kind == .pdfCurrent
                ? [store.selectedTrackIndex] : nil
            Task.detached(priority: .userInitiated) {
                let data = ExportService.pdfData(
                    score: score, trackIndexes: indexes,
                    showChords: showChords, chordTimeline: timeline)
                await MainActor.run {
                    isExporting = false
                    exportKind = kind
                    exportDocument = DataDocument(data: data)
                    showExporter = true
                }
            }
        }
    }

    private func doExportMusicXml() {
        exportKind = .musicXML
        exportDocument = DataDocument(
            data: Data(MusicXMLWriter.xml(for: store.score).utf8))
        showExporter = true
    }

    private func handleLibraryFilesImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            store.importToLibrary(urls: urls)
        case .failure(let error):
            store.errorMessage = error.localizedDescription
        }
    }

    private func handleBackingImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            if let data = try? Data(contentsOf: url) {
                store.loadBacking(data: data,
                                  filename: url.lastPathComponent)
            } else {
                store.errorMessage = language.t(.backingFailed)
            }
        case .failure(let error):
            store.errorMessage = error.localizedDescription
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                store.open(data: data, filename: url.lastPathComponent)
            } catch {
                store.errorMessage = language.t(.readFailed)
                    + ": " + error.localizedDescription
            }
        case .failure(let error):
            store.errorMessage = error.localizedDescription
        }
    }

    private func handleLibraryImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            _ = url.startAccessingSecurityScopedResource()
            retainedLibraryURL = url
            store.samples.saveBookmark(folder: url)
            let library = store.samples
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = library.loadLibrary(folder: url)
                Task { @MainActor in
                    if outcome.bankCount == 0 {
                        store.errorMessage = language.t(.noBankFound)
                    } else {
                        store.autoAssignBankInstruments()
                        store.toastMessage = language.t(.gpLibraryLoaded)
                            + ": \(outcome.bankCount) bank · "
                            + "\(outcome.setCount) set"
                        if !outcome.failures.isEmpty {
                            store.errorMessage = language.t(.bankLoadFailed)
                                + ": " + outcome.failures.joined(separator: ", ")
                        }
                    }
                    store.objectWillChange.send()
                }
            }
        case .failure(let error):
            store.errorMessage = error.localizedDescription
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await loadDroppedURL(provider) {
                    urls.append(url)
                }
            }
            guard !urls.isEmpty else { return }
            var scoreURLs: [URL] = []
            for url in urls {
                let ext = url.pathExtension.lowercased()
                var isDirectory: ObjCBool = false
                _ = FileManager.default.fileExists(
                    atPath: url.path, isDirectory: &isDirectory)
                if LibraryStore.audioExtensions.contains(ext),
                   !isDirectory.boolValue {
                    let scoped = url
                        .startAccessingSecurityScopedResource()
                    let data = try? Data(contentsOf: url)
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                    if let data {
                        store.loadBacking(
                            data: data, filename: url.lastPathComponent)
                    }
                } else {
                    scoreURLs.append(url)
                }
            }
            guard !scoreURLs.isEmpty else { return }
            // Batch-import everything dropped, then open the first
            // score file so a single drop behaves as before.
            store.importToLibrary(urls: scoreURLs)
            if let first = scoreURLs.first(where: {
                LibraryStore.scoreExtensions.contains(
                    $0.pathExtension.lowercased())
            }) {
                let scoped = first.startAccessingSecurityScopedResource()
                let data = try? Data(contentsOf: first)
                if scoped { first.stopAccessingSecurityScopedResource() }
                if let data {
                    store.open(data: data,
                               filename: first.lastPathComponent)
                }
            }
        }
        return true
    }

    private func loadDroppedURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil) { item, _ in
                if let data = item as? Data {
                    continuation.resume(returning: URL(
                        dataRepresentation: data, relativeTo: nil))
                } else {
                    continuation.resume(returning: item as? URL)
                }
            }
        }
    }

    // MARK: Keyboard (single dispatch path, audit B1)

    private func handleKey(_ key: String) {
        switch key {
        case " ":
            store.togglePlay()
        case "shift+space":
            store.togglePlay(resumeFromPause: true)
        case "left":
            store.jumpMeasure(by: -1)
        case "right":
            store.jumpMeasure(by: 1)
        case "up":
            store.moveSelectionString(-1)
        case "down":
            store.moveSelectionString(1)
        case "delete":
            store.deleteSelectedNote()
        case "home":
            store.goToSectionStart()
        case "S":
            store.skipIntro()
        case "[":
            store.setLoopStartToSelection()
        case "]":
            store.setLoopEndToSelection()
        case "shift+left":
            store.extendRange(byMeasures: -1)
        case "shift+right":
            store.extendRange(byMeasures: 1)
        case "cmd+c":
            store.copySelection()
        case "cmd+v":
            store.pasteSelection()
        case "cmd+x":
            store.cutSelection()
        case "cmd+shift+f":
            store.focusMode.toggle()
        case "l":
            store.loopEnabled.toggle()
        case "b", "h", "s", "v", "x", "p", "g", "t":  // "l" stays loop toggle
            store.applyTechniqueKey(key)
        case "q":
            store.quantizeSelection(grid: .eighth)
        case "d", "cmd+d":
            store.duplicateSelectedMeasure()
        case "r":
            store.toggleSelectedBeatRest()
        case "n":
            store.addNote(string: store.selection.string, fret: 0)
        case ";":
            store.setSelectedBeatDots(
                ((store.selectedBeat?.dots ?? 0) + 1) % 3)
        case "'":
            store.cycleSelectedBeatTuplet()
        case ",":
            store.stepSelectedBeatDuration(by: -1)
        case ".":
            store.stepSelectedBeatDuration(by: 1)
        case "+":
            setSpeedLive(store.speed + 0.05)
        case "-":
            setSpeedLive(store.speed - 0.05)
        case "cmd+k":
            showCommandPalette.toggle()
        default:
            if let digit = Int(key), (0...9).contains(digit) {
                let now = Date()
                if let previous = lastDigitValue,
                   now.timeIntervalSince(lastDigitTime) < 0.8,
                   previous * 10 + digit <= 36 {
                    // Second digit of a two-digit fret: merge into the
                    // same edit instead of a fresh undo step per digit
                    // is approximated by replacing the fret value.
                    store.setSelectedNoteFret(previous * 10 + digit)
                    lastDigitValue = nil
                } else {
                    store.setSelectedNoteFret(digit)
                    lastDigitValue = digit
                }
                lastDigitTime = now
            }
        }
    }

    #if os(macOS)
    private func installKeyboardHandling() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [store] event in
            // Never hijack text editing.
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView {
                return event
            }
            let modifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
            let characters = event.charactersIgnoringModifiers?
                .lowercased()
            let key: String?
            if modifiers == .command {
                // Only our editing combos; menu shortcuts (Cmd+O/S/Z)
                // pass through untouched.
                switch characters {
                case "c": key = "cmd+c"
                case "v": key = "cmd+v"
                case "x": key = "cmd+x"
                case "d": key = "cmd+d"
                case "k": key = "cmd+k"
                default: return event
                }
            } else if modifiers == [.command, .shift] {
                guard characters == "f" else { return event }
                key = "cmd+shift+f"
            } else if modifiers.isEmpty || modifiers == .shift {
                switch event.keyCode {
                case 49:                    // space
                    key = modifiers == .shift ? "shift+space" : " "
                case 123:
                    key = modifiers == .shift ? "shift+left" : "left"
                case 124:
                    key = modifiers == .shift ? "shift+right" : "right"
                case 126: key = "up"
                case 125: key = "down"
                case 51, 117: key = "delete"
                case 115: key = "home"
                default:
                    if modifiers == .shift, characters == "s" {
                        key = "S" // Shift+S skips the intro
                    } else {
                        key = characters
                    }
                }
            } else {
                return event
            }
            guard let key, [" ", "shift+space", "left", "right",
                            "up", "down", "delete",
                            "home", "S", "[", "]", "shift+left",
                            "shift+right", "cmd+c", "cmd+v", "cmd+x",
                            "cmd+shift+f", "cmd+d", "cmd+k",
                            "l", "b", "h", "s",
                            "v", "x", "p", "g", "t", "q", "d", "r", "n",
                            ";", "'", ",", ".", "+", "-", "0", "1", "2",
                            "3", "4", "5", "6", "7", "8", "9"]
                            .contains(key) else {
                return event
            }
            Task { @MainActor in
                // Route through the same handler as iOS shortcuts.
                NotificationCenter.default.post(
                    name: .keyboardKeyRequest, object: key)
            }
            _ = store
            return nil
        }
    }

    private func removeKeyboardHandling() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
    #else
    private func installKeyboardHandling() {}
    private func removeKeyboardHandling() {}

    private var iosKeyboardShortcuts: some View {
        Group {
            shortcutButton(" ", key: .space)
            shortcutButton("shift+space", key: .space,
                           modifiers: .shift)
            shortcutButton("left", key: .leftArrow)
            shortcutButton("right", key: .rightArrow)
            shortcutButton("up", key: .upArrow)
            shortcutButton("down", key: .downArrow)
            shortcutButton("delete", key: .delete)
            shortcutButton("+", key: "+")
            shortcutButton("-", key: "-")
            shortcutButton("[", key: "[")
            shortcutButton("]", key: "]")
            shortcutButton("l", key: "l")
            shortcutButton("S", key: "s", modifiers: .shift)
            shortcutButton("shift+left", key: .leftArrow,
                           modifiers: .shift)
            shortcutButton("shift+right", key: .rightArrow,
                           modifiers: .shift)
            shortcutButton("cmd+c", key: "c", modifiers: .command)
            shortcutButton("cmd+v", key: "v", modifiers: .command)
            shortcutButton("cmd+x", key: "x", modifiers: .command)
            shortcutButton("cmd+k", key: "k", modifiers: .command)
            ForEach(["b", "h", "s", "v", "x", "p", "g", "l", "t",
                     "q", "d", "r", "n", ";", "'", ",", "."],
                    id: \.self) { letter in
                shortcutButton(letter,
                               key: KeyEquivalent(Character(letter)))
            }
            ForEach(0...9, id: \.self) { digit in
                shortcutButton("\(digit)",
                               key: KeyEquivalent(Character("\(digit)")))
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func shortcutButton(_ key: String,
                                key equivalent: KeyEquivalent,
                                modifiers: EventModifiers = []) -> some View {
        Button("") { handleKey(key) }
            .keyboardShortcut(equivalent, modifiers: modifiers)
    }
    #endif
}

extension Notification.Name {
    static let keyboardKeyRequest = Notification.Name("keyboardKeyRequest")
    static let importBackingRequest = Notification.Name(
        "importBackingRequest")
}
