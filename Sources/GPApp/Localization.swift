import Foundation
import SwiftUI

// MARK: - Bilingual UI (Chinese / English)
//
// One table, both languages side by side, so a missing translation is
// impossible to ship silently: every key must have a zh and an en entry
// (Tools/check_project.py verifies completeness). Language state is an
// ObservableObject injected through the environment; switching is
// instant and preserves playback/selection/edit state. Default follows
// the system language; the choice is persisted.

enum AppLanguage: String, CaseIterable {
    case system
    case chinese = "zh"
    case english = "en"
}

enum LKey: String, CaseIterable {
    case appName, openScore, undo, redo, saveGp, exportMidi, exportMenu
    case loadDemo, inspector, tracks, scoreInfo, title, artist, tempo
    case measures, source, file, untitled, measureOf, horizontalScroll
    case play, pause, stop, playFromSelection, playFromStart, rendering
    case speed, metronome, loop, loopFrom, loopTo, follow, zoom
    case toneTab, editTab, liveTab, helpTab, settingsTab
    case fretboardTitle, fretboardHint, collapse, expand, pianoHint
    case viewAuto, viewFret, viewPiano, percussionHidden
    case percussionNoFretboard, restLabel, stringLabel, fretLabel
    case fingerLabel, fingerLegend, currentChord, chordHint, showChords
    case preset, pickup, pickupNeck, pickupMiddle, pickupBridge
    case gain, brightness, decay, drive, reverb, delayMix, delayTime
    case chorus, toneNote, soundSource, sourceBundled, sourceSynth
    case sourceGpBank, loadGpLibrary, gpLibraryLoaded, gpLibraryHint
    case currentTrackInstrument, bundledSamples
    case editTitle, selectionInfo, fret, string, duration, dots, rest
    case techniques, bendAmount, semitones, deleteNote, addNote
    case insertBeat, deleteBeat, insertMeasure, deleteMeasure
    case scoreTitleField, tempoBpm, selectNoteHint, voice
    case techHammerOn, techPullOff, techSlide, techVibrato, techPalmMute
    case techDead, techLetRing, techHarmonic, techBend, techGhost
    case techAccent, techTie, techStaccato
    case velocity, tuplet, tupletNone, duplicateMeasure, quantize
    case quantizeGrid, newScore, instrument, tuningPreset, barsCount
    case createBlank, stepEntryHint, techGroupFretting, techGroupMute
    case techGroupExpression, measureOps, undoSteps, redoSteps
    case unsavedState, savedState
    case durationWhole, durationHalf, durationQuarter, durationEighth
    case durationSixteenth, durationThirtySecond, durationSixtyFourth
    case liveTitle, inputDevice, inputChannel, outputDevice
    case channel1, channel2, channelMono, systemDefaultOutput
    case authorizeDevices, startMonitor, stopMonitor, monitorHint
    case inputLevel, monitorPreset, presetClean, presetCrunch
    case presetLead, presetAcoustic, inputGain, noiseGate, guitarVolume
    case accompanimentVolume, tuner, tunerHint, standardTuning
    case latencyInfo, latencyHint, micDenied, noInputDevice
    case outputHintIOS, outputHintMac, deviceListUpdated
    case staff, mixer, countIn, repeatExpand, speedTrainer
    case trainerStep, trainerTarget, transpose, capoSim, capoNone, capoFret
    case sectionJump, sectionPlaceholder, scaleFretboard, scaleOff
    case scaleMajor, scaleMinor, scalePentMaj, scalePentMin, scaleBlues
    case scaleDorian, scaleMixolydian, chordLibrary, chordPlaceholder
    case focusTrack, fixedTempo
    case volume, pan, mute, solo, level
    case roleDrums, roleBass, roleLeadGuitar, roleRhythmGuitar
    case roleAcousticGuitar, roleNylonGuitar, roleMutedGuitar
    case roleKeyboard, roleStrings, roleVoice, roleChoir, roleWind
    case roleBrass, roleSax, roleOrganPad
    case kindAcoustic, kindClean, kindJazz, kindNylon, kindCrunch
    case kindLead, kindBass, kindPiano, kindEpiano, kindMute, kindVoice, kindChoir
    case kindStrings, kindFlute, kindBrass, kindSax, kindOrgan
    case kindVibraphone, kindPad, kindSynthLead, kindDrums
    case pluginSlot, tipPluginSlot, tipPluginMasterSlot
    case settingsTitle, language, languageSystem, languageChinese
    case languageEnglish, languageNote, appearance, appearanceDark
    case close
    case errorTitle, ok, openFailed, readFailed, partialBanner
    case emptyScoreBanner, savedGp, exportedMidi, openedScore
    case dropHint, trainerSpeed, countInLabel
    case sourceDemo, sourcePartial, sourceBinary
    case helpText, shortcutsText, aboutSamples
    case sparseTrackWarning, bankLoadFailed, noBankFound
    case positionTime, beatsPerMeasure, noTrack, presetBypass, inTune, cents
    // Logic-style chrome (control bar / LCD / track list / bottom panel)
    case tracksShort, trackList, bottomPanel, fingeringArea
    case goToStart, barBeat, timeSignature, keySignature
    case chordsTab, scaleTab, master, selectedTrack, selectedNote
    case tuning, noneLabel, loopRange, chordPanelHint, scalePanelHint
    case practicePanelHint, displayOptions
    case library, librarySearch, libraryAll
    case libraryFavorites, libraryRecent, libraryEmpty
    case importScores, importFolder, importingLibrary
    case libraryImported, librarySkipped, unknownArtist
    case favorite, unfavorite, removeFromLibrary
    case lastOpened, neverOpened, openInLibrary
    case stateRestored, backingTrack, importBacking
    case removeBacking, backingOffset, backingOffsetHint
    case backingVolume, backingMute, synthMute
    case backingNone, backingLoaded, backingFailed
    case youtubeLater, cursorMode, cursorBeatLine
    case cursorMeasureHighlight, cursorScrollOnly, focusMode
    case exitFocusMode, keepAwake, displayScale
    case backToPlayback, dragLoopHint, loopSet, clearLoop, tipClearLoop
    case skipIntro, goToLoopStart, editKeyboard
    case editKeyboardHint, copySelection, cutSelection
    case pasteSelection, clipboardEmpty, selectionCopied
    case selectionPasted, writeFromFretboard, writeFromFretboardHint
    case measureIssues, measureIssuesNone, measureTooLong
    case measureTooShort, jumpToIssue, exportWav
    case exportStems, exportPdfCurrent, exportPdfAll
    case exportMusicXml, exportingAudio, exportedWav
    case exportedStems, exportedPdf, exportedMusicXml
    case musicXmlLossTitle, musicXmlLossIntro, musicXmlLossNone
    case lossTechniques, lossBend, lossProgramChanges
    case lossCapo, lossVoices, lossChordDiagrams
    case lossTones, lossDrums, cancel
    case exportAnyway, stemsHint
    // Close/quit prompt for unsaved changes
    case unsavedChangesTitle, unsavedChangesMessage
    case saveAndClose, closeWithoutSaving
    // Note feedback (play-along judging)
    case feedbackTitle, feedbackEnable, feedbackHint
    case waitMode, waitModeHint, muteMyTrack
    case latencyCompensation, sensitivity
    case detectedNote, expectedNotes, accuracy, streak, maxStreak
    case judgedNotes, correctNotes, partialNotes
    case wrongNotes, missedNotes
    case timingEarly, timingLate, timingOnTime
    case waitingForNote, skipNote, settlementTitle
    case bestScore, newBest, perMeasureScore, playAgain, noBestYet
    case feedbackNeedsMonitor, feedbackPercussionTrack
    case resetSession, pointsLabel, micPermissionHint
    // Icon-button tooltips (hover help): one descriptive key per
    // icon-only control, so the function is explained, not just named.
    case tipOpenScore, tipLibrary, tipUndo, tipRedo, tipExport
    case tipSaveScore, tipTrackSelect
    case tipTrackList, tipFingering, tipBottomPanel, tipFocusMode
    case tipInspector, tipGoToStart, tipPlay, tipPause, tipStop
    case tipPlayFromSelection, tipLoop, tipMetronome, tipCountIn, tipTuner
    case tipScoreCanvas
    case tipCloseInspector, tipExpandPanel, tipCollapsePanel
    case tipTabMixer, tipTabEdit, tipTabChords, tipTabScale
    case tipTabPractice, tipTabSettings, tipMute, tipSolo
    case tipFavorite, tipUnfavorite, tipExpandFingering
    case tipCollapseFingering, tipViewAuto, tipViewFret, tipViewPiano
    // Audio Unit plugin host
    case pluginsTitle, pluginTrackChannel, pluginMasterBus
    case pluginMonitorChannel
    case pluginMasterChain, pluginMonitorChain
    case pluginTrackInstrument, pluginTrackEffects
    case pluginAddEffect, pluginNone
    case pluginBypass, pluginOpenUI, pluginRemove, pluginSaveState
    case pluginLoading, pluginInstrumentNone, pluginHint
    case pluginGenericParams, pluginScanning
    case pluginUINoViewTitle, pluginUINoViewBody
    case pluginUIOpenSettings, pluginUIReloadInProcess
    case pluginLoadFailedHint
    case pluginLatency, pluginCompensation
    case tipPluginLatency, tipPluginPDC
    // Audio interface settings (buffer / sample rate / latency)
    case audioSettingsTitle, bufferSize, tipBufferSize
    case numericEntry, numericEntryHint, adjustValueHint
    case menuPlayback, menuEditScore, previousMeasure, nextMeasure
    case sampleRate, tipSampleRate, sampleRateFollow
    case currentSampleRate, actualBuffer, estimatedLatency
    case samplesUnit, bufferBalanced, sampleRateDeviceHint
    case lowLatencyMode, tipLowLatencyMode
    case overloadProtection, tipOverloadProtection, renderLoad
    case overloadRaised, overloadAtMaximum
    case tipInputDevice, tipOutputDevice, tipInputChannel
    // Settings page groups (Logic / Guitar Pro style)
    case settingsAudio, settingsPlayback, settingsScore
    case settingsPractice, settingsAppearance, settingsShortcuts
    case settingsLibrary, settingsSavedNote
    case followPlayback, tipFollowPlayback, tipCursorMode
    case tipHorizontalScroll, tipSpeedSetting, tipKeepAwake
    case measuresPerRow, measuresPerRowAuto, tipMeasuresPerRow
    case tipZoomSetting, showTechniques, tipShowTechniques
    case tipShowChords, tipShowStaff
    case judgeTolerance, toleranceStrict, toleranceStandard
    case toleranceRelaxed, tipJudgeTolerance
    case fontSize, tipFontSize, fontSmall, fontStandard
    case fontLarge, fontExtraLarge, tipAppearanceDark
    case librarySort, sortImported, libraryGroupByArtist
    case tipLibrarySort, tipLibraryGroup, libraryTotal
    case toneSourceTab, tipTabTone, toneInBottomHint
    case pluginTab, newFolder, folderName, renameFolder
    case deleteFolder, moveToFolder, unfiled, libraryDropHint
    case tipLibraryTab, tipNewFolder
    case followTab, tipTabFollow
    // Top10 #1-5 (basic): focus highlight, fixed tempo + live
    // speed, command palette, polyphonic tuner, per-note params.
    case focusTrackHint, focusTrackOn, tipFocusTrack
    case fixedTempoHint, tipFixedTempo, liveSpeedHint
    case commandPalette, commandPaletteHint, commandPaletteEmpty
    case cmdPlayPause, cmdStop, cmdGoToStart, cmdToggleLoop
    case cmdToggleMetronome, cmdToggleCountIn, cmdToggleFocus
    case cmdToggleFixedTempo, cmdSpeedPreset, cmdOpenTuner
    case cmdOpenLibrary, cmdOpenScore, cmdUndo, cmdRedo
    case cmdSelectTrack, cmdJumpSection, cmdBottomPanel
    case tunerMono, tunerPoly, polyTunerHint, polyDetected
    case polySilent, polyInTuneCount
    case notePerformance, notePerfHint, timingOffset
    case durationScale, dynamicsLabel, resetNotePerf
    case pickAttack, pickAttackSoft, pickAttackNormal
    case pickAttackHard
}

@MainActor
final class LanguageStore: ObservableObject {
    @Published var selection: AppLanguage {
        didSet {
            UserDefaults.standard.set(selection.rawValue,
                                      forKey: "appLanguage")
        }
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: "appLanguage") ?? ""
        selection = AppLanguage(rawValue: saved) ?? .system
    }

    var resolved: AppLanguage {
        switch selection {
        case .chinese, .english:
            return selection
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? .chinese : .english
        }
    }

    func t(_ key: LKey) -> String {
        guard let entry = Self.table[key] else { return key.rawValue }
        return resolved == .chinese ? entry.zh : entry.en
    }

    /// Hover tooltip text in both languages (中文 · English),
    /// regardless of the current UI language.
    func bilingual(_ key: LKey) -> String {
        guard let entry = Self.table[key] else { return key.rawValue }
        return entry.zh + " · " + entry.en
    }

    func measureLabel(_ current: Int, _ total: Int) -> String {
        resolved == .chinese
            ? "第 \(current) / \(total) 小节"
            : "Measure \(current) / \(total)"
    }

    func selectionLabel(measure: Int, beat: Int) -> String {
        resolved == .chinese
            ? "第 \(measure) 小节 · 第 \(beat) 拍"
            : "Measure \(measure) · Beat \(beat)"
    }

    func channelLabel(_ channel: Int) -> String {
        resolved == .chinese ? "通道 \(channel)" : "Channel \(channel)"
    }

    func stringFretLabel(string: Int, fret: Int) -> String {
        resolved == .chinese
            ? "\(string) 弦 \(fret) 品"
            : "String \(string), fret \(fret)"
    }

    func errorMessage(for error: Error) -> String {
        if let scoreError = error as? ScoreError {
            switch scoreError {
            case .unrecognizedFormat:
                return resolved == .chinese
                    ? "无法识别的文件格式（支持 .gp / .gpx / .gp5 / .gp4 / .gp3 / .gtp）"
                    : "Unrecognized file format (supports .gp / .gpx / .gp5 / .gp4 / .gp3 / .gtp)"
            case .corrupted(let detail):
                return (resolved == .chinese
                    ? "文件已损坏或解析失败：" : "File is corrupted or could not be parsed: ")
                    + detail
            case .unsupported(let detail):
                return (resolved == .chinese ? "暂不支持：" : "Not supported yet: ")
                    + detail
            }
        }
        return error.localizedDescription
    }

    func sourceLabel(_ sourceFormat: String) -> String {
        switch sourceFormat {
        case "demo": return t(.sourceDemo)
        case "GP1-partial": return t(.sourcePartial)
        default:
            if sourceFormat.hasPrefix("GP"), !sourceFormat.contains("(") {
                return sourceFormat + " " + t(.sourceBinary)
            }
            return sourceFormat
        }
    }

    // DAW terminology glossary (zh / en), used consistently
    // across the whole app — do not coin synonyms:
    //   轨道 Track · 通道 Channel · 通道条 Channel Strip
    //   推子 Fader · 声像 Pan · 静音 Mute · 独奏 Solo
    //   电平表 Meter · 音频效果 Audio FX · 乐器 Instrument
    //   旁通 Bypass · 发送 Send (no aux sends in this app;
    //   the term is reserved, never used for insert/mix knobs)
    //   输出 Output · 监听 Monitor
    //   延迟 Latency · 延迟补偿 PDC (plugin delay compensation)
    //   预混 Premix · 分轨 Stem · 音源 Source · 预设 Preset
    static let table: [LKey: (zh: String, en: String)] = [
        .appName: ("InstPro", "InstPro"),
        .openScore: ("打开谱子", "Open Score"),
        .undo: ("撤销", "Undo"),
        .redo: ("重做", "Redo"),
        .saveGp: ("保存为 .gp", "Save as .gp"),
        .exportMidi: ("导出 MIDI", "Export MIDI"),
        .exportMenu: ("导出", "Export"),
        .loadDemo: ("载入内置示例", "Load Built-in Demo"),
        .inspector: ("检查器", "Inspector"),
        .tracks: ("轨道（点选切换，M 静音 / S 独奏）",
                  "Tracks (tap to select, M mute / S solo)"),
        .scoreInfo: ("乐谱信息", "Score Info"),
        .title: ("标题", "Title"),
        .artist: ("艺术家", "Artist"),
        .tempo: ("速度", "Tempo"),
        .measures: ("小节", "Measures"),
        .source: ("来源", "Source"),
        .file: ("文件", "File"),
        .untitled: ("（无标题）", "(Untitled)"),
        .measureOf: ("小节", "Measure"),
        .horizontalScroll: ("横向滚动", "Horizontal Scroll"),
        .play: ("播放", "Play"),
        .pause: ("暂停", "Pause"),
        .stop: ("停止", "Stop"),
        .playFromSelection: ("从选中处播放", "Play from Selection"),
        .playFromStart: ("从头播放", "Play from Start"),
        .rendering: ("渲染音频中…", "Rendering audio…"),
        .speed: ("速度", "Speed"),
        .metronome: ("节拍器", "Metronome"),
        .loop: ("循环", "Loop"),
        .loopFrom: ("循环起始小节", "Loop start measure"),
        .loopTo: ("至", "to"),
        .follow: ("跟随", "Follow"),
        .zoom: ("缩放", "Zoom"),
        .toneTab: ("音色", "Tone"),
        .editTab: ("编辑", "Edit"),
        .liveTab: ("监听", "Monitor"),
        .helpTab: ("说明", "Help"),
        .settingsTab: ("设置", "Settings"),
        .fretboardTitle: ("指板 / 琴键指法", "Fretboard / Piano Fingering"),
        .fretboardHint: ("点指板或琴键可试听", "Tap the fretboard or keys to preview"),
        .collapse: ("收起", "Collapse"),
        .expand: ("展开指板", "Expand Fretboard"),
        .pianoHint: ("琴键", "Piano"),
        .viewAuto: ("自动", "Auto"),
        .viewFret: ("指板", "Fretboard"),
        .viewPiano: ("键盘", "Keyboard"),
        .percussionHidden: ("当前是打击乐轨，不显示指板/键盘（点上方按钮可临时查看）",
                            "Percussion track: fingering view hidden (use the buttons above to peek)"),
        .percussionNoFretboard: ("当前是打击乐轨，指板/琴键无对应音符（仍可点奏）",
                                 "Percussion track: no fretboard notes (still tappable)"),
        .restLabel: ("（休止）", "(rest)"),
        .stringLabel: ("弦", "string"),
        .fretLabel: ("品", "fret"),
        .fingerLabel: ("指", "finger"),
        .fingerLegend: ("粗体=谱内指法 · 斜体=推算",
                        "Bold = in score · Italic = suggested"),
        .currentChord: ("当前和弦", "Current Chord"),
        .chordHint: ("点谱面上的和弦名或音符查看指法图",
                     "Tap a chord name or note in the score to see the fingering"),
        .showChords: ("显示和弦名", "Show Chord Names"),
        .preset: ("通道预设", "Channel Preset"),
        .pickup: ("拾音器（电吉他/贝斯）", "Pickup (electric guitar / bass)"),
        .pickupNeck: ("琴颈（暖、圆）", "Neck (warm, round)"),
        .pickupMiddle: ("中间（均衡）", "Middle (balanced)"),
        .pickupBridge: ("琴桥（亮、冲）", "Bridge (bright, punchy)"),
        .gain: ("增益", "Gain"),
        .brightness: ("亮度", "Brightness"),
        .decay: ("衰减", "Decay"),
        .drive: ("失真", "Drive"),
        .reverb: ("混响", "Reverb"),
        .delayMix: ("延迟混合", "Delay Mix"),
        .delayTime: ("延迟时间（秒）", "Delay Time (s)"),
        .chorus: ("合唱", "Chorus"),
        .toneNote: ("音色修改在下次播放时生效；播放中修改会自动从当前位置重新渲染。",
                    "Tone changes apply on next play; changing them during playback re-renders from the current position."),
        .soundSource: ("音源", "Sound Source"),
        .sourceBundled: ("内嵌采样 + 合成回退", "Bundled samples + synth fallback"),
        .sourceSynth: ("纯合成", "Synthesis only"),
        .sourceGpBank: ("GP 音色库", "GP Soundbank"),
        .loadGpLibrary: ("加载 GP 音色库", "Load GP Soundbank"),
        .gpLibraryLoaded: ("GP 音色库已加载", "GP soundbank loaded"),
        .gpLibraryHint: ("选择 Guitar Pro 音色库文件夹（Mac 默认 /Library/Application Support/Arobas Music/Soundbanks）。采样只在本机使用，不上传、不复制。",
                         "Choose the Guitar Pro soundbank folder (Mac default: /Library/Application Support/Arobas Music/Soundbanks). Samples stay on this device; nothing is uploaded or copied."),
        .currentTrackInstrument: ("当前轨道乐器", "Track Instrument"),
        .bundledSamples: ("（内嵌采样）", "(Bundled samples)"),
        .editTitle: ("编辑", "Edit"),
        .selectionInfo: ("选区", "Selection"),
        .fret: ("品位", "Fret"),
        .string: ("弦（1 = 最细）", "String (1 = thinnest)"),
        .duration: ("时值", "Duration"),
        .dots: ("附点", "Dots"),
        .rest: ("休止符", "Rest"),
        .techniques: ("技巧（点选开关）", "Techniques (tap to toggle)"),
        .bendAmount: ("推弦幅度（半音）", "Bend amount (semitones)"),
        .semitones: ("半音", "semitones"),
        .deleteNote: ("删除音符", "Delete Note"),
        .addNote: ("添加音符", "Add Note"),
        .insertBeat: ("插入一拍", "Insert Beat"),
        .deleteBeat: ("删除本拍", "Delete Beat"),
        .insertMeasure: ("在此后插入小节", "Insert Measure After"),
        .deleteMeasure: ("删除小节", "Delete Measure"),
        .scoreTitleField: ("标题", "Title"),
        .tempoBpm: ("速度 BPM", "Tempo (BPM)"),
        .selectNoteHint: ("点选谱面上的音符进行编辑，或在当前拍添加音符：",
                          "Tap a note in the score to edit it, or add a note to the current beat:"),
        .voice: ("声部", "Voice"),
        .techHammerOn: ("击弦", "Hammer-on"),
        .techPullOff: ("勾弦", "Pull-off"),
        .techSlide: ("滑音", "Slide"),
        .techVibrato: ("揉弦", "Vibrato"),
        .techPalmMute: ("闷音", "Palm mute"),
        .techDead: ("死音", "Dead note"),
        .techLetRing: ("延音", "Let ring"),
        .techHarmonic: ("泛音", "Harmonic"),
        .techBend: ("推弦", "Bend"),
        .techGhost: ("幽灵音", "Ghost note"),
        .techAccent: ("重音", "Accent"),
        .techTie: ("延音线", "Tie"),
        .techStaccato: ("断奏", "Staccato"),
        .velocity: ("力度", "Velocity"),
        .tuplet: ("连音", "Tuplet"),
        .tupletNone: ("无连音", "No tuplet"),
        .duplicateMeasure: ("复制小节", "Duplicate Measure"),
        .quantize: ("量化", "Quantize"),
        .quantizeGrid: ("量化网格", "Quantize Grid"),
        .newScore: ("新建空白谱", "New Blank Score"),
        .instrument: ("乐器", "Instrument"),
        .tuningPreset: ("调弦", "Tuning"),
        .barsCount: ("小节数", "Bars"),
        .createBlank: ("新建并开始打谱", "Create & Start Step Entry"),
        .stepEntryHint: ("逐音打谱：选时值 → 敲数字写品位 / 点指板写音 → 自动前进 → 保存 .gp",
                         "Step entry: pick a duration, type frets or tap the fretboard, auto-advance, then Save .gp"),
        .techGroupFretting: ("左手", "Fretting Hand"),
        .techGroupMute: ("制音 / 延音", "Muting & Ring"),
        .techGroupExpression: ("表情", "Expression"),
        .measureOps: ("小节 / 选区", "Bars & Selection"),
        .undoSteps: ("可撤销", "Undo"),
        .redoSteps: ("可重做", "Redo"),
        .unsavedState: ("未保存", "Unsaved"),
        .savedState: ("已保存", "Saved"),
        .durationWhole: ("全音符", "Whole"),
        .durationHalf: ("二分", "Half"),
        .durationQuarter: ("四分", "Quarter"),
        .durationEighth: ("八分", "Eighth"),
        .durationSixteenth: ("十六分", "Sixteenth"),
        .durationThirtySecond: ("三十二分", "Thirty-second"),
        .durationSixtyFourth: ("六十四分", "Sixty-fourth"),
        .liveTitle: ("监听 Monitor", "Monitor"),
        .inputDevice: ("输入设备（声卡/麦克风）", "Input device (interface / mic)"),
        .inputChannel: ("输入通道", "Input channel"),
        .outputDevice: ("输出设备", "Output device"),
        .channel1: ("通道 1（左）", "Channel 1 (left)"),
        .channel2: ("通道 2（右）", "Channel 2 (right)"),
        .channelMono: ("单声道合并", "Mono mix"),
        .systemDefaultOutput: ("系统默认输出", "System default output"),
        .authorizeDevices: ("授权并列出设备", "Authorize & List Devices"),
        .startMonitor: ("开启吉他监听", "Start Guitar Monitor"),
        .stopMonitor: ("关闭吉他监听", "Stop Guitar Monitor"),
        .monitorHint: ("未开启监听。建议戴耳机监听，避免音箱啸叫。",
                       "Monitor is off. Headphones recommended to avoid feedback."),
        .inputLevel: ("输入电平表", "Input Meter"),
        .monitorPreset: ("监听链预设", "Monitor Chain Preset"),
        .presetClean: ("清音", "Clean"),
        .presetCrunch: ("过载", "Crunch"),
        .presetLead: ("失真主音", "Lead distortion"),
        .presetAcoustic: ("原声直通（木吉他拾音）", "Acoustic direct (pickup)"),
        .inputGain: ("输入增益", "Input gain"),
        .noiseGate: ("噪声门阈值", "Noise Gate Threshold"),
        .guitarVolume: ("监听推子", "Monitor Fader"),
        .accompanimentVolume: ("输出推子", "Output Fader"),
        .tuner: ("调音器", "Tuner"),
        .tunerHint: ("开启监听后拨弦", "Pluck a string after starting the monitor"),
        .standardTuning: ("标准调弦 E2 A2 D3 G3 B3 E4",
                          "Standard tuning E2 A2 D3 G3 B3 E4"),
        .latencyInfo: ("采样率 / 延迟", "Sample rate / latency"),
        .latencyHint: ("延迟大时：声卡采样率设 48kHz、buffer 设 64–128；或用声卡硬件直连监听（Direct Monitor），软件里把监听推子拉到 0 只开调音器。",
                       "For lower latency set the interface to 48 kHz with a 64–128 buffer, or use hardware Direct Monitor and set the monitor fader to 0 to keep only the tuner."),
        .micDenied: ("麦克风权限被拒绝或无可用设备：请在系统设置里允许本 App 使用麦克风，确认声卡已连接后重试。",
                     "Microphone permission denied or no device available. Allow microphone access in system settings, check the interface connection, and try again."),
        .noInputDevice: ("先点下方授权按钮", "Tap Authorize below first"),
        .outputHintIOS: ("iPad 输出跟随系统路由：在控制中心选择输出设备；插入声卡后自动切换。",
                         "On iPad, output follows the system route: choose the output in Control Center; a connected interface is used automatically."),
        .outputHintMac: ("Mac 可直接选择输出声卡；输入/输出设备切换后监听链会自动重建。",
                         "On Mac you can pick the output interface directly; the monitor chain rebuilds when devices change."),
        .deviceListUpdated: ("已授权，设备列表已更新。选好输入设备和通道后点「开启吉他监听」。",
                             "Authorized. Device list updated — pick an input device and channel, then start the monitor."),
        .staff: ("五线谱", "Staff"),
        .mixer: ("混音台", "Mixer"),
        .countIn: ("预备拍", "Count-in"),
        .repeatExpand: ("反复展开", "Expand repeats"),
        .speedTrainer: ("速度训练", "Speed trainer"),
        .trainerStep: ("每圈 +", "Per loop +"),
        .trainerTarget: ("至", "to"),
        .transpose: ("移调", "Transpose"),
        .capoSim: ("变调夹模拟", "Capo simulation"),
        .capoNone: ("无", "None"),
        .capoFret: ("品", "fret"),
        .sectionJump: ("段落", "Section"),
        .sectionPlaceholder: ("跳转…", "Jump to…"),
        .scaleFretboard: ("音阶指板", "Scale fretboard"),
        .scaleOff: ("关", "Off"),
        .scaleMajor: ("大调", "Major"),
        .scaleMinor: ("小调", "Minor"),
        .scalePentMaj: ("大调五声", "Major pentatonic"),
        .scalePentMin: ("小调五声", "Minor pentatonic"),
        .scaleBlues: ("布鲁斯", "Blues"),
        .scaleDorian: ("Dorian", "Dorian"),
        .scaleMixolydian: ("Mixolydian", "Mixolydian"),
        .chordLibrary: ("和弦库", "Chord library"),
        .chordPlaceholder: ("查询…", "Look up…"),
        .focusTrack: ("专注当前轨道 Focus", "Focus Track"),
        .fixedTempo: ("固定速度", "Fixed tempo"),
        .volume: ("推子", "Fader"),
        .pan: ("声像", "Pan"),
        .mute: ("静音", "Mute"),
        .solo: ("独奏", "Solo"),
        .level: ("电平表", "Meter"),
        .roleDrums: ("鼓", "Drums"),
        .roleBass: ("贝斯", "Bass"),
        .roleLeadGuitar: ("主音吉他", "Lead guitar"),
        .roleRhythmGuitar: ("节奏吉他", "Rhythm guitar"),
        .roleAcousticGuitar: ("木吉他", "Acoustic guitar"),
        .roleNylonGuitar: ("尼龙吉他", "Nylon guitar"),
        .roleMutedGuitar: ("闷音吉他", "Muted guitar"),
        .roleKeyboard: ("键盘", "Keyboard"),
        .roleStrings: ("弦乐", "Strings"),
        .roleVoice: ("人声", "Voice"),
        .roleChoir: ("合唱", "Choir"),
        .roleWind: ("管乐", "Wind"),
        .roleBrass: ("铜管", "Brass"),
        .roleSax: ("萨克斯", "Saxophone"),
        .roleOrganPad: ("风琴/铺底", "Organ / pad"),
        .kindAcoustic: ("钢弦木吉他（Steel式）", "Steel acoustic (Steel-style)"),
        .kindClean: ("清音电吉他（Strat式）", "Clean electric (Strat-style)"),
        .kindJazz: ("爵士电吉他（Jazz ES式）", "Jazz electric (ES-style)"),
        .kindNylon: ("尼龙弦（Concerto式）", "Nylon (Concerto-style)"),
        .kindCrunch: ("过载节奏（Angus式）", "Crunch rhythm (Angus-style)"),
        .kindLead: ("失真主音（Metal式）", "Lead distortion (Metal-style)"),
        .kindBass: ("电贝斯（Modern式）", "Electric bass (Modern-style)"),
        .kindPiano: ("钢琴/键盘", "Piano / keyboard"),
        .kindEpiano: ("电钢琴", "Electric piano"),
        .kindMute: ("闷音练习", "Muted practice"),
        .kindVoice: ("人声", "Voice"),
        .kindChoir: ("合唱", "Choir"),
        .kindStrings: ("弦乐组", "String ensemble"),
        .kindFlute: ("长笛/管乐", "Flute / wind"),
        .kindBrass: ("铜管", "Brass"),
        .kindSax: ("萨克斯", "Saxophone"),
        .kindOrgan: ("风琴", "Organ"),
        .kindVibraphone: ("颤音琴", "Vibraphone"),
        .kindPad: ("合成铺底", "Synth pad"),
        .kindSynthLead: ("合成主音", "Synth lead"),
        .kindDrums: ("鼓组", "Drum kit"),
        .pluginSlot: ("音频效果 Audio FX", "Insert"),
        .tipPluginSlot: ("单通道乐器 Instrument 槽：给这一轨道加载 AU 乐器作音源，可旁通 Bypass 或打开插件界面", "Load an AU instrument plugin as this track's sound source; bypass or open its UI"),
        .tipPluginMasterSlot: ("输出 Output 音频效果 Audio FX：给总线加载 AU 效果，可旁通 Bypass 或打开插件界面", "Output insert: load an AU effect on the bus; bypass or open its UI"),
        .settingsTitle: ("设置", "Settings"),
        .language: ("界面语言", "Interface Language"),
        .languageSystem: ("跟随系统", "Follow System"),
        .languageChinese: ("中文", "中文 (Chinese)"),
        .languageEnglish: ("English", "English"),
        .languageNote: ("切换立即生效，不影响播放、选区与编辑状态；选择会被记住。",
                        "Switching takes effect immediately without affecting playback, selection or edits, and is remembered."),
        .appearance: ("外观", "Appearance"),
        .appearanceDark: ("深色（固定，避免谱面刺眼）",
                          "Dark (fixed, easy on the eyes)"),
        .close: ("关闭", "Close"),
        .errorTitle: ("出错了", "Something went wrong"),
        .ok: ("好", "OK"),
        .openFailed: ("打开失败", "Could not open"),
        .readFailed: ("读取文件失败", "Could not read file"),
        .partialBanner: ("部分解析：这是 Guitar Pro 1 老格式（.gtp），已读取标题、轨道与调弦，音符编码无公开规格、未解码，谱面为空。播放与导出已禁用。",
                         "Partial parse: this is the legacy Guitar Pro 1 format (.gtp). Title, tracks and tunings were read, but the note encoding is undocumented and not decoded, so the score is empty. Playback and export are disabled."),
        .emptyScoreBanner: ("这份谱没有可播放的音符，播放与导出已禁用。",
                            "This score has no playable notes; playback and export are disabled."),
        .savedGp: ("已保存 .gp（本软件可回读，未经 Guitar Pro 本体验证）",
                   "Saved .gp (readable by this app; not verified in Guitar Pro itself)"),
        .exportedMidi: ("已导出 MIDI", "Exported MIDI"),
        .openedScore: ("已打开", "Opened"),
        .dropHint: ("松开鼠标，打开谱子", "Release to open the score"),
        .trainerSpeed: ("速度训练", "Speed trainer"),
        .countInLabel: ("预备拍", "Count-in"),
        .sourceDemo: ("内置示例", "Built-in demo"),
        .sourcePartial: ("GP1 (.gtp) 部分解析：音符未解码",
                         "GP1 (.gtp) partial parse: notes not decoded"),
        .sourceBinary: ("二进制", "binary"),
        .helpText: ("""
        使用说明
        · 把谱子文件拖进窗口，或点「打开谱子」选择文件。支持 .gp（GP7/8）、.gpx（GP6）、.gp5/.gp4/.gp3，以及老格式 .gtp（GP1 部分解析）。
        · 左侧轨道列表切换轨道，M 静音、S 独奏；底部「混音台」页签用通道条调每轨推子/声像、看电平表与插入插件状态。顶部控制栏中部 LCD 显示小节.拍、速度、拍号与调号，右侧为播放控制。
        · 谱面上方可折叠的「指法」区里，指板与琴键跟随播放/选区高亮并给出指法建议，点按可试听；底部「音阶」页签可叠加音阶显示。
        · 点选音符后在底部「编辑」页签改品位/弦/时值/技巧，可撤销重做；右侧检查器显示选中轨道摘要与单通道插件链（乐器 Instrument + 音频效果 Audio FX，与输出 Output 插件分开），音色与音源在底部「音色（音源）」页签调。保存 .gp 与导出 MIDI 保留变速、反复与混音设置。
        · 底部「监听」页签调整速度/循环/速度训练，并选择声卡输入/输出与通道，开启监听通道插入链与调音器；在「弹奏反馈」里开启跟弹判定后，播放时按选中轨实时判定对错/早晚，Wait 模式弹对才前进，练完有结算与历史最佳。
        · 播放控制（Logic 式）：空格从起点播放、暂停时回到起点，⇧空格暂停在原地并从暂停处续播；←/→ 跳到上/下一小节第一拍（⇧←/→ 扩展选区），双击谱面从该小节开始播放，单击选拍试听、拖拽框选循环。
        · 可加载本机 Guitar Pro 音色库文件夹，按轨选择乐器；采样只在本机使用。
        """, """
        How to use
        · Drop a score file into the window, or tap Open Score. Supports .gp (GP7/8), .gpx (GP6), .gp5/.gp4/.gp3, and legacy .gtp (GP1 partial parse).
        · Switch tracks in the track list on the left; M mutes, S solos. The Mixer tab at the bottom sets per-track fader/pan with channel-strip meters and insert status. The LCD in the top control bar shows bar.beat, tempo, time signature and key; transport controls are on the right.
        · In the collapsible Fingering area above the score, the fretboard and piano follow playback/selection with fingering suggestions; tap to preview. The Scale tab at the bottom overlays scales on them.
        · Tap a note and edit fret/string/duration/techniques in the Edit tab at the bottom, with undo/redo; the Inspector on the right shows the selected track and its track-channel plugin chain (Instrument + Audio FX, separate from the Output plugins), and tone/source live in the Tone (Source) tab at the bottom. Saving .gp and exporting MIDI preserve tempo changes, repeats and mixer settings.
        · In the Monitor tab at the bottom, adjust speed/loop/speed trainer and choose interface input/output and channel for the monitor-channel insert chain and tuner. Enable Note Feedback there to judge your playing against the selected track in real time (correct/wrong/early/late), with a wait mode that advances only when you play the right note, plus a practice summary and per-song best.
        · Transport (Logic-style): Space plays from the start point and pauses back to it; Shift+Space pauses in place and resumes. Left/Right jump to the previous/next measure (Shift+Left/Right extends the selection); double-click the score to play from that measure; click to select/preview, drag to select a loop.
        · You can load a local Guitar Pro soundbank folder and assign instruments per track; samples stay on this device.
        """),
        .shortcutsText: ("""
        快捷键：空格 从起点播放/暂停回起点 · ⇧空格 暂停在原地/从暂停处续播 · ←/→ 跳到上/下一小节第一拍（播放中跳转续播）· 双击谱面从该小节播放 · ↑/↓ 换弦 · 数字写品位（连打两位）· B/H/S/V/X/P 效果 · [ ] 设循环 · Home 回段首 · ⇧S 跳前奏 · ⇧←/→ 扩展选区 · ⌘C/⌘V/⌘X 复制粘贴剪切 · L 循环开关 · ⇧⌘F 专注模式 · Delete 删音符 · +/− 变速 · ⌘O 打开 · ⌘S 保存 .gp · ⌘Z 撤销 · ⇧⌘Z 重做
        """, """
        Shortcuts: Space play from start point / pause back to it · Shift+Space pause in place / resume · ←/→ jump to previous/next measure (keeps playing) · Double-click score to play from that measure · ↑/↓ change string · digits write frets (two-digit) · B/H/S/V/X/P techniques · [ ] set loop · Home section start · Shift+S skip intro · Shift+←/→ extend selection · Cmd+C/V/X copy/paste/cut · L loop · Shift+Cmd+F focus mode · Delete removes note · +/− speed · Cmd+O open · Cmd+S save .gp · Cmd+Z undo · Shift+Cmd+Z redo
        """),
        .aboutSamples: ("内嵌采样（951 个 FLAC）：电吉他 Karoryfer Shinyguitar、木吉他/尼龙/贝斯 Meta Open Sound（CC0）；钢琴 Salamander Grand Piano V3 by Alexander Holm（CC BY 3.0）；鼓组 Drum samples provided by DrumGizmo.org / MuldjordKit by Lars Muldjord（CC BY 4.0）；电钢/颤音琴/合唱/人声/风琴/铺底/合成主音 MuseScore_General（MIT）；弦乐/铜管/长笛 VSCO 2 CE（CC0）；萨克斯 VCSL（CC0）。许可原文见 Resources/Samples/LICENSES。Ogg Vorbis 解码使用 stb_vorbis（public domain）。",
                        "Bundled samples (951 FLAC): electric guitars Karoryfer Shinyguitar, acoustic/nylon/bass Meta Open Sound (CC0); piano Salamander Grand Piano V3 by Alexander Holm (CC BY 3.0); drums: Drum samples provided by DrumGizmo.org / MuldjordKit by Lars Muldjord (CC BY 4.0); e-piano/vibraphone/choir/voice/organ/pad/synth-lead MuseScore_General (MIT); strings/brass/flute VSCO 2 CE (CC0); sax VCSL (CC0). License texts in Resources/Samples/LICENSES. Ogg Vorbis decoding uses stb_vorbis (public domain)."),
        .sparseTrackWarning: ("该轨道音符很少，可能与原曲不符（谱面本身缺失或解析未覆盖）。",
                              "This track has very few notes and may not match the original recording (missing in the file or not covered by the parser)."),
        .bankLoadFailed: ("音色库加载失败", "Soundbank load failed"),
        .noBankFound: ("所选文件夹里没找到 .gp7bank / 乐器配置",
                       "No .gp7bank files or instrument sets found in the selected folder"),
        .positionTime: ("位置", "Position"),
        .beatsPerMeasure: ("拍/小节", "beats/measure"),
        .noTrack: ("没有可显示的轨道", "No track to display"),
        .presetBypass: ("旁通（直通 Flat）", "Bypass (Flat)"),
        .inTune: ("准", "In tune"),
        .cents: ("音分", "cents"),
        .tracksShort: ("轨道", "Tracks"),
        .trackList: ("轨道列表", "Track List"),
        .bottomPanel: ("底部面板", "Bottom Panel"),
        .fingeringArea: ("指法", "Fingering"),
        .goToStart: ("回到开头", "Go to Start"),
        .barBeat: ("小节.拍", "Bar.Beat"),
        .timeSignature: ("拍号", "Time Sig."),
        .keySignature: ("调号", "Key"),
        .chordsTab: ("和弦", "Chords"),
        .scaleTab: ("音阶", "Scale"),
        .master: ("输出 Output", "Output"),
        .selectedTrack: ("选中轨道", "Selected Track"),
        .selectedNote: ("选中音符", "Selected Note"),
        .tuning: ("调弦", "Tuning"),
        .noneLabel: ("无", "None"),
        .loopRange: ("循环范围（小节）", "Loop Range (measures)"),
        .chordPanelHint: ("点和弦库中的和弦可在当前轨道试听指法；谱面和弦名随移调/变调夹同步变化。",
                          "Tap a chord in the library to preview its fingering on the current track; chord names in the score follow transpose/capo."),
        .scalePanelHint: ("音阶叠加显示在指法区的指板与琴键上；移调与变调夹模拟影响播放与和弦名显示。",
                          "The scale is overlaid on the fretboard and piano in the fingering area; transpose and capo simulation affect playback and chord names."),
        .practicePanelHint: ("速度、循环与速度训练在这里调整；声卡监听与调音器在右侧。",
                             "Speed, loop and the speed trainer live here; interface monitoring and the tuner are on the right."),
        .displayOptions: ("谱面显示", "Score Display"),
        .library: ("曲库", "Library"),
        .pluginTab: ("插件", "Plugins"),
        .newFolder: ("新建文件夹", "New Folder"),
        .folderName: ("文件夹名称", "Folder name"),
        .renameFolder: ("重命名文件夹", "Rename Folder"),
        .deleteFolder: ("删除文件夹", "Delete Folder"),
        .moveToFolder: ("移动到文件夹", "Move to Folder"),
        .unfiled: ("未分类", "Unfiled"),
        .libraryDropHint: ("把谱子文件或文件夹拖到这里导入；打开过的曲目会自动保存在曲库。单击或双击曲目快速打开并恢复该曲状态。",
                           "Drop score files or folders here to import; opened songs are saved automatically. Click or double-click a song to open it and restore its state."),
        .tipLibraryTab: ("曲库：打开过的曲目、拖入导入、文件夹整理", "Library: opened songs, drag-in import, folders"),
        .tipNewFolder: ("新建曲库文件夹", "Create a library folder"),
        .librarySearch: ("搜索标题或艺人", "Search title or artist"),
        .libraryAll: ("全部", "All"),
        .libraryFavorites: ("收藏", "Favorites"),
        .libraryRecent: ("最近打开", "Recent"),
        .libraryEmpty: ("曲库是空的。导入谱子文件或整个文件夹开始。", "The library is empty. Import score files or a whole folder to start."),
        .importScores: ("导入谱子（可多选）", "Import Scores (multiple)"),
        .importFolder: ("导入文件夹", "Import Folder"),
        .importingLibrary: ("正在导入曲库…", "Importing into library…"),
        .libraryImported: ("已导入曲库", "Imported into library"),
        .librarySkipped: ("个文件无法解析，已跳过", "file(s) could not be parsed and were skipped"),
        .unknownArtist: ("未知艺人", "Unknown Artist"),
        .favorite: ("收藏", "Favorite"),
        .unfavorite: ("取消收藏", "Remove Favorite"),
        .removeFromLibrary: ("从曲库移除", "Remove from Library"),
        .lastOpened: ("上次打开", "Last opened"),
        .neverOpened: ("未打开过", "Never opened"),
        .openInLibrary: ("打开", "Open"),
        .stateRestored: ("已恢复上次的速度/循环/混音设置", "Restored last speed / loop / mixer settings"),
        .backingTrack: ("原曲伴奏", "Backing Track"),
        .importBacking: ("导入原曲音频", "Import Backing Audio"),
        .removeBacking: ("移除伴奏", "Remove Backing"),
        .backingOffset: ("对齐偏移（毫秒）", "Alignment offset (ms)"),
        .backingOffsetHint: ("偏移 = 谱子第一小节在原曲中的时间点；正值表示原曲开头有前奏空白。播放中调整会立即重新对齐。", "Offset = where measure 1 falls in the recording; positive when the recording has an intro before the score starts. Adjusting during playback re-aligns immediately."),
        .backingVolume: ("伴奏推子", "Backing Fader"),
        .backingMute: ("静音原曲", "Mute backing"),
        .synthMute: ("静音合成轨（只跟原曲）", "Mute synth tracks (backing only)"),
        .backingNone: ("尚未导入原曲。支持 mp3 / wav / m4a / aac / flac，拖到窗口也可以。", "No backing track yet. Supports mp3 / wav / m4a / aac / flac; you can also drop the file into the window."),
        .backingLoaded: ("原曲已载入", "Backing track loaded"),
        .backingFailed: ("原曲音频无法播放", "Backing audio could not be loaded"),
        .youtubeLater: ("YouTube 跟练为二期功能，本期先支持本地音频。", "YouTube play-along is planned for phase two; this phase supports local audio."),
        .cursorMode: ("光标模式", "Cursor Mode"),
        .cursorBeatLine: ("节拍线", "Beat line"),
        .cursorMeasureHighlight: ("小节高亮", "Measure highlight"),
        .cursorScrollOnly: ("只滚动（无光标）", "Scroll only (no cursor)"),
        .focusMode: ("专注模式", "Focus Mode"),
        .exitFocusMode: ("退出专注模式", "Exit Focus Mode"),
        .keepAwake: ("播放时防休眠", "Keep screen awake while playing"),
        .displayScale: ("显示缩放", "Display scale"),
        .backToPlayback: ("回到播放位置", "Back to Playback Position"),
        .clearLoop: ("清除循环区", "Clear Loop"),
        .tipClearLoop: ("清除框选的循环区域", "Clear the selected loop region"),
        .dragLoopHint: ("在谱面上拖拽可框选小节并自动循环", "Drag across the score to select measures and loop them"),
        .loopSet: ("循环已设置", "Loop set"),
        .skipIntro: ("跳过前奏", "Skip Intro"),
        .goToLoopStart: ("回到段首/循环首", "Go to Section / Loop Start"),
        .editKeyboard: ("键盘编辑", "Keyboard Editing"),
        .editKeyboardHint: ("数字写品位（连打两位）· ←/→ 跳小节 ↑/↓ 换弦 · ,/. 时值 ; 附点 ' 连音 R 休止 N 加音 · B 推弦 H 击勾 S 滑音 V 颤音 X 死音 P 闷音 G 泛音 T 延音线（L 循环） · Q 量化 D 复制小节 · ⌘C/⌘X/⌘V 复制剪切粘贴 · ⌘Z/⇧⌘Z 撤销重做",
                            "Digits write frets (two digits ok) · arrows jump bars / change string · ,/. duration, ; dots, ' tuplet, R rest, N add note · B bend H hammer/pull S slide V vibrato X dead P palm-mute G harmonic, T tie (L = loop) · Q quantize, D duplicate bar · Cmd+C/X/V copy/cut/paste · Cmd+Z/Shift+Cmd+Z undo/redo"),
        .copySelection: ("复制选区", "Copy Selection"),
        .cutSelection: ("剪切选区", "Cut Selection"),
        .pasteSelection: ("粘贴选区", "Paste Selection"),
        .clipboardEmpty: ("剪贴板是空的", "Clipboard is empty"),
        .selectionCopied: ("选区已复制", "Selection copied"),
        .selectionPasted: ("选区已粘贴", "Selection pasted"),
        .writeFromFretboard: ("指板点选写音", "Write notes from fretboard"),
        .writeFromFretboardHint: ("开启后点指板/琴键把音符写进当前拍并前进一拍；关闭时只试听。", "When on, tapping the fretboard/piano writes the note into the current beat and advances; when off it only previews."),
        .measureIssues: ("小节时长问题", "Measure Duration Issues"),
        .measureIssuesNone: ("所有小节时长完整", "All measures are complete"),
        .measureTooLong: ("过长", "too long"),
        .measureTooShort: ("不足", "incomplete"),
        .jumpToIssue: ("跳到第一个问题小节", "Jump to First Issue"),
        .exportWav: ("导出 WAV（整曲）", "Export WAV (full mix)"),
        .exportStems: ("导出分轨 Stems（文件夹）", "Export Stems (folder)"),
        .exportPdfCurrent: ("导出 PDF（当前轨道）", "Export PDF (current track)"),
        .exportPdfAll: ("导出 PDF（全部轨道）", "Export PDF (all tracks)"),
        .exportMusicXml: ("导出 MusicXML", "Export MusicXML"),
        .exportingAudio: ("正在渲染音频…", "Rendering audio…"),
        .exportedWav: ("已导出 WAV", "Exported WAV"),
        .exportedStems: ("已导出分轨文件夹", "Exported stems folder"),
        .exportedPdf: ("已导出 PDF", "Exported PDF"),
        .exportedMusicXml: ("已导出 MusicXML", "Exported MusicXML"),
        .musicXmlLossTitle: ("MusicXML 丢失内容提示", "MusicXML: what will be lost"),
        .musicXmlLossIntro: ("MusicXML 无法完整表达以下内容，导出后请知悉：", "MusicXML cannot fully represent the following; please note before exporting:"),
        .musicXmlLossNone: ("未发现会丢失的内容。", "Nothing will be lost."),
        .lossTechniques: ("部分演奏技巧（闷音/死音/泛音/延音等）只能近似或丢失", "Some techniques (palm mute / dead note / harmonic / let ring) are approximated or lost"),
        .lossBend: ("推弦幅度与曲线丢失", "Bend amount and curve are lost"),
        .lossProgramChanges: ("中途换乐器（program change）丢失", "Mid-score instrument changes are lost"),
        .lossCapo: ("变调夹信息丢失（音高按实际发音写出）", "Capo information is lost (pitches written as sounding)"),
        .lossVoices: ("多声部保留但声部归属可能变化", "Multiple voices are kept but voice assignment may change"),
        .lossChordDiagrams: ("和弦指法图丢失（只保留和弦名）", "Chord fingering diagrams are lost (chord names kept)"),
        .lossTones: ("音色/混音/移调设置不随 MusicXML 导出", "Tone / mixer / transpose settings are not exported"),
        .lossDrums: ("鼓轨按音高写出，鼓组映射可能不对应", "Drums are written by pitch; kit mapping may not match"),
        .cancel: ("取消", "Cancel"),
        .exportAnyway: ("仍然导出", "Export Anyway"),
        .unsavedChangesTitle: ("有未保存的修改", "Unsaved Changes"),
        .unsavedChangesMessage: ("当前乐谱有未保存的修改。关闭前要保存为 .gp 吗？", "The current score has unsaved changes. Save it as .gp before closing?"),
        .saveAndClose: ("保存并关闭", "Save and Close"),
        .closeWithoutSaving: ("不保存关闭", "Close Without Saving"),
        .stemsHint: ("每轨一个 WAV，按当前音色/推子/声像渲染，可直接拖进 Logic。", "One WAV per track at current tone/fader/pan, ready to drop into Logic."),
        .feedbackTitle: ("弹奏反馈（跟弹判定）", "Note Feedback (play-along judging)"),
        .feedbackEnable: ("开启跟弹判定", "Enable note feedback"),
        .feedbackHint: ("播放时按当前选中轨判定你弹的音：对了变绿，错了/漏了变红，早/晚有箭头提示。建议戴耳机，并开启下方「静音我这轨」，避免音箱里的合成声被麦克风收进去误判。", "While playing, your input is judged against the selected track: green for correct, red for wrong or missed, arrows for early or late. Headphones recommended; keep Mute my track on so the speakers' synth sound is not picked up and misjudged."),
        .waitMode: ("Wait 模式（弹对再前进）", "Wait mode (advance when correct)"),
        .waitModeHint: ("播放会在每个音符处停住等你弹对（和弦需弹齐），弹对自动继续；按播放键或「跳过」可跳过当前音。", "Playback holds at each note until you play it correctly (all chord tones), then continues automatically. Press play or Skip to skip the current note."),
        .muteMyTrack: ("静音我这轨的合成声", "Mute my track's synth"),
        .latencyCompensation: ("监听延迟补偿（毫秒）", "Monitor latency compensation (ms)"),
        .sensitivity: ("检测灵敏度", "Detection sensitivity"),
        .detectedNote: ("检测到", "Detected"),
        .expectedNotes: ("期望音符", "Expected"),
        .accuracy: ("准确率", "Accuracy"),
        .streak: ("连对", "Streak"),
        .maxStreak: ("最大连对", "Best streak"),
        .judgedNotes: ("已判定", "Judged"),
        .correctNotes: ("弹对", "Correct"),
        .partialNotes: ("和弦不全", "Partial chord"),
        .wrongNotes: ("弹错", "Wrong"),
        .missedNotes: ("漏弹", "Missed"),
        .timingEarly: ("早了", "Early"),
        .timingLate: ("晚了", "Late"),
        .timingOnTime: ("正点", "On time"),
        .waitingForNote: ("等你弹对当前音符…", "Waiting for the correct note…"),
        .skipNote: ("跳过此音", "Skip note"),
        .settlementTitle: ("练习结算", "Practice Summary"),
        .bestScore: ("历史最佳", "Best"),
        .newBest: ("新纪录！", "New best!"),
        .perMeasureScore: ("每小节得分", "Score by measure"),
        .playAgain: ("再练一遍", "Practice again"),
        .noBestYet: ("暂无历史最佳（判定满 8 个音后记录）", "No best yet (recorded after 8 judged notes)"),
        .feedbackNeedsMonitor: ("先开启上方吉他监听，判定才能听到你的琴。", "Start the guitar monitor above so judging can hear your instrument."),
        .feedbackPercussionTrack: ("当前是打击乐轨，无法判定；请切换到吉他/贝斯轨。", "Percussion track cannot be judged; switch to a guitar or bass track."),
        .resetSession: ("重置本轮判定", "Reset this round"),
        .pointsLabel: ("得分", "Points"),
        .tipOpenScore: ("打开谱子文件（.gp / .gpx / .gp5 等），也可直接把文件拖进窗口", "Open a score file (.gp / .gpx / .gp5 …), or drop a file into the window"),
        .tipLibrary: ("曲库：导入、搜索并打开已收藏的谱子", "Library: import, search and open saved scores"),
        .tipUndo: ("撤销上一步编辑（⌘Z）", "Undo the last edit (Cmd+Z)"),
        .tipRedo: ("重做刚撤销的编辑（⇧⌘Z）", "Redo the undone edit (Shift+Cmd+Z)"),
        .tipExport: ("导出：保存 .gp、MIDI、WAV、分轨、PDF 或 MusicXML", "Export: save .gp, MIDI, WAV, stems, PDF or MusicXML"),
        .tipSaveScore: ("保存当前谱子为 .gp 文件（顶栏常驻，不用进导出菜单）", "Save the current score as a .gp file (always in the top bar)"),
        .tipTrackSelect: ("选择当前轨道：谱面、指法、音色与右侧检查器的单通道插入链都跟随选中轨道", "Select the current track: score, fingering, tone and the inspector track-channel insert chain follow it"),
        .tipTrackList: ("显示 / 隐藏左侧轨道列表", "Show / hide the track list on the left"),
        .tipFingering: ("显示 / 隐藏谱面上方的指板 / 键盘指法区", "Show / hide the fretboard / piano fingering area above the score"),
        .tipBottomPanel: ("显示 / 隐藏底部面板（混音台、音色（音源）、监听、编辑、和弦、设置）", "Show / hide the bottom panel (mixer, tone/source, monitor, edit, chords, settings)"),
        .tipFocusMode: ("专注模式：只留谱面与播放控制，隐藏其它面板", "Focus mode: score and transport only, other panels hidden"),
        .tipInspector: ("显示 / 隐藏右侧检查器（选中轨道/音符摘要；音色与音源在底部页签）", "Show / hide the inspector on the right (selected track/note summary; tone and source are in the bottom tabs)"),
        .tipGoToStart: ("停止播放并回到谱子开头", "Stop playback and return to the start of the score"),
        .tipPlay: ("从起点播放（空格）；⇧空格从暂停处续播", "Play from the start point (Space); Shift+Space resumes from pause"),
        .tipPause: ("暂停并回到起点（空格）；⇧空格暂停在原地", "Pause and return to the start point (Space); Shift+Space pauses in place"),
        .tipScoreCanvas: ("单击选拍并试听 · 双击从该小节播放 · 拖拽框选循环 · ←/→ 跳到上/下一小节", "Click to select and preview · Double-click to play from that measure · Drag to select a loop · Left/Right jump a measure"),
        .tipStop: ("停止播放并回到起始位置", "Stop playback and return to the start position"),
        .tipPlayFromSelection: ("从当前选中的音符处开始播放", "Play from the currently selected note"),
        .tipLoop: ("循环播放选中的小节范围（谱面上拖拽可框选）", "Loop the selected measure range (drag across the score to select)"),
        .tipMetronome: ("节拍器：播放时叠加节拍点击声", "Metronome: add click sounds during playback"),
        .tipCountIn: ("预备拍：正式播放前先数一小节", "Count-in: one bar of clicks before playback starts"),
        .tipCloseInspector: ("关闭检查器", "Close the inspector"),
        .tipTuner: ("调音器：弹出浮窗，拨弦看音名与音分偏差，准音绿光。需先开启监听。", "Tuner: popover showing note name and cents deviation, green glow when in tune. Start the monitor first."),
        .tipExpandPanel: ("展开底部面板", "Expand the bottom panel"),
        .tipCollapsePanel: ("收起底部面板", "Collapse the bottom panel"),
        .tipTabMixer: ("混音台 Mixer：每轨通道条的推子、声像、静音 / 独奏、电平表与插入插件状态", "Mixer: channel-strip fader, pan, mute / solo, meter and insert status per track"),
        .tipTabEdit: ("编辑：改选中音符的品位、弦、时值与技巧", "Edit: change the selected note's fret, string, duration and techniques"),
        .tipTabChords: ("和弦：当前和弦指法图、和弦库试听、音阶叠加与移调/变调夹", "Chords: current chord diagram, chord library preview, scale overlay, transpose and capo"),
        .tipTabScale: ("音阶：把音阶叠加到指板 / 键盘上，含移调与变调夹", "Scale: overlay a scale on the fretboard / piano, with transpose and capo"),
        .tipTabPractice: ("监听 Monitor：速度、循环、速度训练与声卡监听", "Monitor: speed, loop, speed trainer and interface monitoring"),
        .followTab: ("跟弹", "Play Along"),
        .tipTabFollow: ("跟弹 Play Along：判定开关、Wait 模式、判定容差、准确率与连对", "Play Along: judging on/off, wait mode, tolerance, accuracy and streak"),
        .focusTrackHint: ("只听当前轨，其余轨变暗", "Hear only this track; others dim"),
        .focusTrackOn: ("专注中", "Focused"),
        .tipFocusTrack: ("专注当前轨道 Focus：只听这一轨（F 按钮），其余轨道变暗；播放中切换立即生效", "Focus Track: hear only this track (F button), other tracks dim; switching applies during playback"),
        .fixedTempoHint: ("忽略谱内速度变化，全程按谱面速度", "Ignore tempo changes in the score; keep the written tempo throughout"),
        .tipFixedTempo: ("固定速度：忽略谱内变速记号，全程一个速度；播放中切换立即生效", "Fixed tempo: ignore written tempo changes; switching applies during playback"),
        .liveSpeedHint: ("播放中拖动速度立即从当前位置变速", "Drag speed during playback to change tempo from the current position"),
        .commandPalette: ("命令面板", "Command Palette"),
        .commandPaletteHint: ("搜索命令…（↑↓ 选择，Enter 执行，Esc 关闭）", "Search commands… (arrows to choose, Enter to run, Esc to close)"),
        .commandPaletteEmpty: ("没有匹配的命令", "No matching commands"),
        .cmdPlayPause: ("播放 / 暂停", "Play / Pause"),
        .cmdStop: ("停止", "Stop"),
        .cmdGoToStart: ("回到开头", "Go to Start"),
        .cmdToggleLoop: ("开关循环", "Toggle Loop"),
        .cmdToggleMetronome: ("开关节拍器", "Toggle Metronome"),
        .cmdToggleCountIn: ("开关预备拍", "Toggle Count-in"),
        .cmdToggleFocus: ("开关专注当前轨道", "Toggle Focus Track"),
        .cmdToggleFixedTempo: ("开关固定速度", "Toggle Fixed Tempo"),
        .cmdSpeedPreset: ("速度设为", "Set Speed to"),
        .cmdOpenTuner: ("打开调音器", "Open Tuner"),
        .cmdOpenLibrary: ("打开曲库", "Open Library"),
        .cmdOpenScore: ("打开谱子…", "Open Score…"),
        .cmdUndo: ("撤销", "Undo"),
        .cmdRedo: ("重做", "Redo"),
        .cmdSelectTrack: ("切换轨道", "Select Track"),
        .cmdJumpSection: ("跳到段落", "Jump to Section"),
        .cmdBottomPanel: ("打开底部面板", "Open Bottom Panel"),
        .tunerMono: ("单音", "Single"),
        .tunerPoly: ("复音", "Poly"),
        .polyTunerHint: ("扫弦同时检测各弦：亮起=检测到该弦音高，精确音分请切单音逐弦确认", "Strum to detect all strings at once: lit = that string's pitch detected; use Single mode for exact cents"),
        .polyDetected: ("已检测", "Detected"),
        .polySilent: ("未检测", "—"),
        .polyInTuneCount: ("检测到", "Detected"),
        .notePerformance: ("每音符演奏参数", "Per-note Performance"),
        .notePerfHint: ("力度/重音/闷音等技巧立即影响播放；时值偏移、时值缩放与拨弦强度保存在本机（按音符），待接入渲染与导出", "Velocity/accent/mute techniques affect playback now; timing offset, duration scale and pick attack are stored on this device per note, pending render/export wiring"),
        .timingOffset: ("时值偏移 ms", "Timing offset ms"),
        .durationScale: ("时值缩放", "Duration scale"),
        .dynamicsLabel: ("力度记号", "Dynamics"),
        .resetNotePerf: ("重置该音符参数", "Reset Note Parameters"),
        .pickAttack: ("拨弦强度", "Pick attack"),
        .pickAttackSoft: ("轻", "Soft"),
        .pickAttackNormal: ("中", "Normal"),
        .pickAttackHard: ("重", "Hard"),
        .tipTabSettings: ("设置与说明：语言、外观、快捷键与采样许可", "Settings and help: language, appearance, shortcuts and sample licenses"),
        .tipMute: ("静音这一轨（M）", "Mute this track (M)"),
        .tipSolo: ("独奏这一轨，只听它（S）", "Solo this track — hear only it (S)"),
        .tipFavorite: ("收藏到曲库收藏夹", "Add to library favorites"),
        .tipUnfavorite: ("取消收藏", "Remove from favorites"),
        .tipExpandFingering: ("展开指法区（指板 / 键盘与当前和弦）", "Expand the fingering area (fretboard / piano and current chord)"),
        .tipCollapseFingering: ("收起指法区，只留当前和弦名", "Collapse the fingering area, keeping only the current chord name"),
        .tipViewAuto: ("按乐器自动选择指板或键盘", "Choose fretboard or piano automatically by instrument"),
        .tipViewFret: ("临时查看指板（切换轨道后恢复自动）", "Peek at the fretboard (back to automatic on track change)"),
        .tipViewPiano: ("临时查看键盘（切换轨道后恢复自动）", "Peek at the piano (back to automatic on track change)"),
        .pluginsTitle: ("插件 Plugins · AU", "Plugins · AU"),
        .pluginTrackChannel: ("单通道 Track Channel", "Track Channel"),
        .pluginMasterBus: ("输出 Output", "Output"),
        .pluginMonitorChannel: ("监听通道 Monitor", "Monitor Channel"),
        .pluginMasterChain: ("音频效果 Audio FX · 预混 Premix", "Audio FX · Premix"),
        .pluginMonitorChain: ("音频效果 Audio FX · 外接乐器输入", "Audio FX · Live Input"),
        .pluginTrackInstrument: ("乐器 Instrument（AU）", "Instrument (AU)"),
        .pluginTrackEffects: ("音频效果 Audio FX（串联）", "Audio FX (Serial)"),
        .pluginAddEffect: ("添加音频效果…", "Add Audio FX…"),
        .pluginNone: ("（无）", "(none)"),
        .pluginBypass: ("旁通", "Bypass"),
        .pluginOpenUI: ("打开界面", "Open UI"),
        .pluginRemove: ("移除", "Remove"),
        .pluginSaveState: ("保存预设", "Save preset"),
        .pluginLoading: ("加载中…", "Loading…"),
        .pluginInstrumentNone: ("不使用（内嵌采样/合成）", "None (bundled samples / synth)"),
        .pluginHint: ("扫描本机 Audio Unit 乐器与效果。每条轨道都能挂自己的单通道插件链：乐器 Instrument + 串联音频效果 Audio FX（检查器跟随选中轨道，混音台通道条显示各轨插件状态）；无乐器的轨道以采样分轨 Stem 过其插入链，有乐器则乐器替代采样再过插入链。输出 Output插入作用于整曲预混，监听通道插入作用于外接乐器输入；预设状态按歌曲自动保存恢复。仅支持 Audio Unit，不支持 VST3。",
                      "Scans this device for Audio Unit instruments and effects. Every track can carry its own track-channel chain: Instrument + serial Audio FX (the inspector follows the selected track; mixer channel strips show each track's plugin state). Without an instrument the track's sample stem runs through its inserts; with one, the instrument replaces the samples and then feeds the inserts. Output inserts process the premix, Monitor Channel inserts the live input; preset state is saved per song. Audio Unit only; VST3 is not supported."),
        .pluginGenericParams: ("参数", "Parameters"),
        .pluginScanning: ("正在扫描 Audio Unit…", "Scanning Audio Units…"),
        .pluginUINoViewTitle: ("插件界面未能显示", "Plugin UI could not be shown"),
        .pluginUINoViewBody: ("该插件没有提供可显示的界面，或其界面被 macOS 安全机制拦截。请不要降低 Gatekeeper / 系统安全性：打开「系统设置 > 隐私与安全性」，在页面下方找到被拦截的插件或 App，点「仍要打开 / 允许」，然后回到这里重新点「打开界面」。若仍无界面，可用面板中的「参数」滑杆调节该插件。",
                               "This plugin provided no displayable UI, or macOS security blocked it. Do not lower Gatekeeper / system security: open System Settings > Privacy & Security, find the blocked plugin or app near the bottom, click \"Open Anyway / Allow\", then come back and click \"Open UI\" again. If it still has no UI, use the Parameters sliders in the panel."),
        .pluginUIOpenSettings: ("打开隐私与安全性设置", "Open Privacy & Security Settings"),
        .pluginUIReloadInProcess: ("进程内重新加载并打开界面", "Reload in-process and open UI"),
        .pluginLoadFailedHint: ("若系统拦截了该插件，请到「系统设置 > 隐私与安全性」点「仍要打开 / 允许」后重试；不要降低 Gatekeeper 安全性。",
                                 "If macOS blocked this plugin, allow it in System Settings > Privacy & Security (\"Open Anyway / Allow\") and retry; do not lower Gatekeeper security."),
        .pluginLatency: ("延迟", "Latency"),
        .pluginCompensation: ("延迟补偿 PDC", "PDC Comp"),
        .tipPluginLatency: ("该通道插件延迟（samples 与 ms，按插件采样率换算）与自动延迟补偿量（+samples）。补偿把各通道对齐到延迟最大的通道；旁通的插件不计入。插件延迟变化时自动更新。",
                            "This channel's plugin latency (samples and ms, converted at the plugin sample rate) and its automatic delay compensation (+samples). Compensation aligns every channel to the highest-latency channel; bypassed plugins are excluded. Updates automatically when plugin latency changes."),
        .tipPluginPDC: ("自动延迟补偿（PDC）：把延迟较小的通道用延迟线延后，与延迟最大的通道对齐。默认开；关掉后各通道按自身插件延迟发声，可能错位。监听链同样参与对齐，补偿较大时监听手感会变迟，可在此关掉。",
                        "Plugin delay compensation (PDC): delays lower-latency channels with a delay line so they align with the highest-latency channel. On by default; off lets each channel sound at its own plugin latency, which can flam. The monitor chain aligns too, so large compensation makes live monitoring feel late — turn it off here if so."),
        .audioSettingsTitle: ("音频（外接声卡）", "Audio (Interface)"),
        .bufferSize: ("缓冲区大小", "Buffer Size"),
        .numericEntry: ("输入数值", "Enter Value"),
        .numericEntryHint: ("右键或双击数字直接输入，回车确认，Esc 取消", "Right-click or double-click a number to type a value; Return confirms, Esc cancels"),
        .adjustValueHint: ("上下滑动调整数值", "Swipe up or down to adjust the value"),
        .menuPlayback: ("播放", "Playback"),
        .menuEditScore: ("编辑乐谱", "Edit Score"),
        .previousMeasure: ("上一小节", "Previous Measure"),
        .nextMeasure: ("下一小节", "Next Measure"),
        .tipBufferSize: ("声卡 I/O 缓冲：越小延迟越低、CPU 负担越重，太小会爆音。256 为平衡档（默认）；64/128 适合监听练琴，512/1024 适合混音或电脑吃力时。设备可能拒绝或取整，下方显示实际值。", "Interface I/O buffer: smaller means lower latency but more CPU load, and too small crackles. 256 is the balanced default; 64/128 suit live monitoring, 512/1024 suit mixing or a struggling computer. The device may refuse or round the request; the actual value is shown below."),
        .sampleRate: ("采样率", "Sample Rate"),
        .tipSampleRate: ("默认跟随设备当前采样率。选定 44.1/48/96 kHz 会请求声卡切换（影响整台设备，其它软件也会跟着变）；设备不支持的档位会被禁用，切换后显示实际采样率。练琴推荐 48 kHz。", "Follows the device's current rate by default. Choosing 44.1/48/96 kHz asks the interface to switch (device-wide; other apps follow too). Rates the device does not support are disabled, and the actual rate is shown after switching. 48 kHz is recommended for practice."),
        .sampleRateFollow: ("跟随设备", "Follow Device"),
        .currentSampleRate: ("当前设备采样率", "Current device sample rate"),
        .actualBuffer: ("实际缓冲", "Actual buffer"),
        .estimatedLatency: ("估算延迟（单程缓冲）", "Estimated latency (one-way buffer)"),
        .samplesUnit: ("采样点", "samples"),
        .bufferBalanced: ("平衡", "Balanced"),
        .sampleRateDeviceHint: ("灰色的采样率是当前设备不支持的档位。", "Greyed-out rates are not supported by the current device."),
        .lowLatencyMode: ("低延迟模式", "Low-Latency Mode"),
        .tipLowLatencyMode: ("开启后缓冲降到 128 采样点（已选 64 则保持 64），监听和跟弹判定反应最快；关闭后恢复开启前的缓冲大小，不会丢失你原来的选择。", "Drops the buffer to 128 samples (64 stays 64 if already chosen) for the fastest monitoring and note-feedback response. Switching it off restores your previous buffer size."),
        .overloadProtection: ("CPU 过载保护", "CPU Overload Protection"),
        .tipOverloadProtection: ("监听时监测渲染/分析负载与爆音（回调迟到）：持续过载或频繁爆音时自动把缓冲升一档并提示，避免持续卡顿。升档会被记住，你随时可手动调回。", "While monitoring, watches render/analysis load and dropouts (late callbacks). On sustained overload or repeated glitches it raises the buffer one step and tells you, instead of crackling on. The new size is remembered; you can lower it manually any time."),
        .renderLoad: ("渲染/分析负载", "Render / analysis load"),
        .overloadRaised: ("检测到过载/爆音，缓冲已自动升至", "Overload or dropouts detected — buffer raised to"),
        .overloadAtMaximum: ("检测到过载/爆音，但缓冲已是最大档（1024）。请关闭其它占用 CPU 的软件，或降低采样率。", "Overload or dropouts detected, but the buffer is already at its maximum (1024). Close other CPU-heavy apps or lower the sample rate."),
        .tipInputDevice: ("吉他/贝斯接入的声卡或麦克风。选好后在下方选通道，点「开启吉他监听」即可听见并调音、跟弹判定。", "The interface or microphone your guitar/bass is plugged into. Pick the channel below, then start the monitor for sound, tuner and note feedback."),
        .tipOutputDevice: ("监听声音从哪个设备输出。建议与输入用同一块声卡并戴耳机，延迟最低且不会啸叫。", "Where the monitored sound comes out. Using the same interface as the input, with headphones, gives the lowest latency and no feedback."),
        .tipInputChannel: ("乐器插在声卡的哪一路输入：通道 1/2 或多通道声卡的任意一路；「单声道合并」把所有通道混在一起。", "Which interface input your instrument is plugged into: channel 1/2, any channel of a multi-channel interface, or a mono mix of all channels."),
        .settingsAudio: ("音频", "Audio"),
        .settingsPlayback: ("播放", "Playback"),
        .settingsScore: ("谱面", "Score"),
        .settingsPractice: ("练习", "Practice"),
        .settingsAppearance: ("外观", "Appearance"),
        .settingsShortcuts: ("快捷键", "Keyboard Shortcuts"),
        .settingsLibrary: ("曲库", "Library"),
        .settingsSavedNote: ("所有设置自动保存，下次打开自动恢复；每首歌单独记住的速度/循环/混音在打开该歌时优先。", "All settings save automatically and are restored next launch. Per-song speed/loop/mixer memory takes precedence when that song is reopened."),
        .followPlayback: ("跟随播放滚动", "Follow Playback (scroll)"),
        .tipFollowPlayback: ("播放时谱面自动滚动跟随播放光标；关闭后可自由翻看谱面，播放位置不受影响。", "The score scrolls to follow the playhead during playback. Turn it off to browse freely while playback continues."),
        .tipCursorMode: ("播放光标的样子：节拍线、小节高亮，或只滚动不显示光标。", "How the playhead looks: a beat line, a highlighted measure, or scroll-only with no cursor."),
        .tipHorizontalScroll: ("谱面改为横向一长行滚动（适合大屏跟弹）；关闭为纵向分行排版。", "Lay the score out as one long horizontal row (good for play-along on a big screen); off means vertical systems."),
        .tipSpeedSetting: ("默认播放速度（30%–150%）。每首歌会单独记住自己的速度，打开时以该歌的为准。", "Default playback speed (30%–150%). Each song remembers its own speed, which wins when the song is reopened."),
        .tipKeepAwake: ("播放或专注模式时防止屏幕休眠，避免练到一半黑屏。", "Keep the screen awake during playback or focus mode, so it does not dim mid-practice."),
        .measuresPerRow: ("每行小节数", "Measures per Row"),
        .measuresPerRowAuto: ("自动", "Automatic"),
        .tipMeasuresPerRow: ("谱面每行排几个小节：自动按拍号排（4/4 为 4 小节，宽拍号/极密小节自动减少）；选定数字则固定每行小节数（段落/反复处仍可能提前换行）。", "Measures per system: Automatic follows the time signature (4 in 4/4, fewer for wide meters or very dense measures); a fixed number locks the row length, though section/repeat breaks may still end a row early."),
        .tipZoomSetting: ("谱面缩放（50%–250%），只影响显示大小，不影响播放。每首歌会单独记住自己的缩放。", "Score zoom (50%–250%); display only, playback is unaffected. Each song remembers its own zoom."),
        .showTechniques: ("显示技法标记", "Show Technique Marks"),
        .tipShowTechniques: ("谱面上的 P.M.、推弦、滑音、击弦/勾弦、揉弦等技法符号。关闭后谱面更干净，但看不到演奏法提示。", "Technique symbols on the score: P.M., bends, slides, hammer-ons/pull-offs, vibrato and more. Hiding them cleans up the score but removes playing hints."),
        .tipShowChords: ("在谱面上方显示和弦名，随移调/变调夹同步变化。", "Show chord names above the score; they follow transpose and capo simulation."),
        .tipShowStaff: ("在六线谱上方同时显示五线谱。", "Show standard notation above the tab staff."),
        .judgeTolerance: ("判定容差", "Judging Tolerance"),
        .toleranceStrict: ("严格", "Strict"),
        .toleranceStandard: ("标准", "Standard"),
        .toleranceRelaxed: ("宽松", "Relaxed"),
        .tipJudgeTolerance: ("跟弹判定有多宽容：严格 ±35 音分/±30% 拍窗，标准 ±50 音分/±40%（默认），宽松 ±75 音分/±45%。新手或延迟大时选宽松，练准度选严格。", "How forgiving note feedback is: Strict ±35 cents / ±30% beat window, Standard ±50 cents / ±40% (default), Relaxed ±75 cents / ±45%. Pick Relaxed when starting out or with high latency, Strict to train precision."),
        .fontSize: ("界面字体大小", "Interface Font Size"),
        .tipFontSize: ("整个界面的文字大小。谱面品位数字大小由「谱面缩放」控制，不受此影响。", "Text size across the whole interface. Fret numbers on the score are sized by Score Zoom instead."),
        .fontSmall: ("小", "Small"),
        .fontStandard: ("标准", "Standard"),
        .fontLarge: ("大", "Large"),
        .fontExtraLarge: ("特大", "Extra Large"),
        .tipAppearanceDark: ("深色固定：谱面与界面保持深灰低亮度，长时间看谱不刺眼。", "Dark is fixed: score and interface stay dim dark-grey, easy on the eyes for long sessions."),
        .librarySort: ("排序方式", "Sort By"),
        .sortImported: ("最近导入", "Recently Imported"),
        .libraryGroupByArtist: ("按艺人分组", "Group by Artist"),
        .tipLibrarySort: ("曲库列表的排序：标题、艺人、最近打开或最近导入。", "Library list order: by title, artist, recently opened, or recently imported."),
        .tipLibraryGroup: ("曲库按艺人分组显示；关闭后为一整列按所选排序排列。", "Group the library by artist; off shows one flat list in the chosen sort order."),
        .libraryTotal: ("曲库共", "Library:"),
        .toneSourceTab: ("音色（音源）", "Tone (Source)"),
        .tipTabTone: ("音色与音源：通道预设/拾音器/效果、内嵌采样或 GP 音色库；AU 乐器与插入链在右侧检查器单通道区调", "Tone and sound source: channel preset/pickup/effects, bundled samples or GP soundbank; AU Instrument and Audio FX live in the inspector track channel"),
        .toneInBottomHint: ("音色与音源选项在底部「音色（音源）」页签里调。", "Tone and sound-source options live in the Tone (Source) tab at the bottom."),
        .micPermissionHint: ("麦克风/声卡权限只用于练琴监听、调音器与跟弹判定，音频只在本机实时分析，不录音、不上传。", "Microphone / interface access is used only for practice monitoring, the tuner and note feedback. Audio is analyzed on this device in real time; nothing is recorded or uploaded."),
    ]
}

extension ToneKind {
    var localizationKey: LKey {
        switch self {
        case .acoustic: return .kindAcoustic
        case .clean: return .kindClean
        case .jazz: return .kindJazz
        case .nylon: return .kindNylon
        case .crunch: return .kindCrunch
        case .lead: return .kindLead
        case .bass: return .kindBass
        case .piano: return .kindPiano
        case .epiano: return .kindEpiano
        case .mute: return .kindMute
        case .voice: return .kindVoice
        case .choir: return .kindChoir
        case .strings: return .kindStrings
        case .flute: return .kindFlute
        case .brass: return .kindBrass
        case .sax: return .kindSax
        case .organ: return .kindOrgan
        case .vibraphone: return .kindVibraphone
        case .pad: return .kindPad
        case .synthLead: return .kindSynthLead
        case .drums: return .kindDrums
        }
    }
}

extension MixRole {
    var localizationKey: LKey {
        switch roleKey {
        case "drums": return .roleDrums
        case "bass": return .roleBass
        case "leadGuitar": return .roleLeadGuitar
        case "rhythmGuitar": return .roleRhythmGuitar
        case "acousticGuitar": return .roleAcousticGuitar
        case "nylonGuitar": return .roleNylonGuitar
        case "mutedGuitar": return .roleMutedGuitar
        case "keyboard": return .roleKeyboard
        case "strings": return .roleStrings
        case "voice": return .roleVoice
        case "choir": return .roleChoir
        case "wind": return .roleWind
        case "brass": return .roleBrass
        case "sax": return .roleSax
        default: return .roleOrganPad
        }
    }
}
