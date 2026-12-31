import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Bilingual literal for the take/calibration panels. Proper
/// LKey entries belong in Localization.swift; until that file
/// is in scope these follow the same zh/en resolution.
@MainActor
private func bi(_ language: LanguageStore,
                _ zh: String, _ en: String) -> String {
    language.resolved == .chinese ? zh : en
}

// MARK: - Note feedback UI (panel / HUD / settlement)

/// Practice-tab section: enable judging, wait mode, latency and
/// sensitivity, live detected-vs-expected readout and session stats.
struct FeedbackPanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore

    private var feedback: FeedbackController { store.feedback }

    var body: some View {
        PanelSection(title: language.t(.feedbackTitle)) {
            Toggle(language.t(.feedbackEnable),
                   isOn: Binding(
                       get: { feedback.isEnabled },
                       set: { feedback.isEnabled = $0 }))
            if feedback.isEnabled {
                if !live.isMonitoring {
                    Text(language.t(.feedbackNeedsMonitor))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.chord)
                }
                if !feedback.selectedTrackJudgeable {
                    Text(language.t(.feedbackPercussionTrack))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.chord)
                }
                Toggle(language.t(.waitMode),
                       isOn: Binding(
                           get: { feedback.waitMode },
                           set: { feedback.waitMode = $0 }))
                Toggle(language.t(.muteMyTrack),
                       isOn: Binding(
                           get: { feedback.muteMyTrack },
                           set: { feedback.muteMyTrack = $0 }))
                LabeledSlider(
                    label: language.t(.latencyCompensation),
                    value: Binding(
                        get: { feedback.latencyCompensationMs },
                        set: { feedback.latencyCompensationMs = $0 }),
                    range: 0...120, format: "%.0f")
                LabeledSlider(
                    label: language.t(.sensitivity),
                    value: Binding(
                        get: { feedback.sensitivity },
                        set: { feedback.sensitivity = $0 }),
                    range: 0...1, format: "%.2f")
                detectedExpectedRow
                statsRow
                if feedback.isWaiting {
                    HStack(spacing: LayoutGrid.gap) {
                        ProgressView().controlSize(.small)
                        Text(language.t(.waitingForNote))
                            .font(Theme.sectionHeader)
                            .foregroundColor(Theme.playGreen)
                        Button(language.t(.skipNote)) {
                            feedback.skipWaiting()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                HStack(spacing: LayoutGrid.gap) {
                    Button(language.t(.resetSession)) {
                        feedback.resetSession()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text(bestLabel)
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
                Text(language.t(.waitModeHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
            }
            Text(language.t(.feedbackHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
            Text(language.t(.micPermissionHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
        }
        .font(Theme.controlLabelSmall)
        .toggleStyle(.switch)
        .controlSize(.small)
        .onAppear { feedback.refreshBest() }
    }

    private var bestLabel: String {
        guard let best = feedback.best else {
            return language.t(.noBestYet)
        }
        return "\(language.t(.bestScore)) "
            + "\(Int((best.accuracy * 100).rounded()))% · "
            + "\(language.t(.maxStreak)) \(best.maxStreak)"
    }

    private var detectedExpectedRow: some View {
        DetectedExpectedRow(
            detected: feedback.detected,
            expected: feedback.expectedNotes.map {
                PitchName.name(pitch: $0.pitch,
                               preferFlats: store.preferFlats)
            }.joined(separator: " "),
            flash: feedback.flash,
            preferFlats: store.preferFlats)
    }

    private var statsRow: some View {
        let stats = feedback.stats
        return HStack(spacing: 14) {
            statCell(language.t(.accuracy),
                     "\(Int((stats.accuracy * 100).rounded()))%")
            statCell(language.t(.streak), "\(stats.currentStreak)")
            statCell(language.t(.maxStreak), "\(stats.maxStreak)")
            statCell(language.t(.judgedNotes),
                     "\(stats.judged)/\(feedback.totalEvents)")
            statCell(language.t(.pointsLabel), "\(stats.points)")
            Spacer()
        }
    }

    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.callout.bold().monospacedDigit())
                .foregroundColor(Theme.text)
        }
    }
}


/// Detected-vs-expected readout. Observes the scoped
/// DetectedPitchState directly, so a detected-note change
/// (~20 Hz throttle, only on change) redraws this row alone
/// instead of forwarding through FeedbackController ->
/// DocumentStore to the whole view tree. Expected notes and
/// the verdict flash still arrive as plain values from the
/// panel, refreshed at judging-event rate as before.
private struct DetectedExpectedRow: View {
    @ObservedObject var detected: DetectedPitchState
    var expected: String
    var flash: FeedbackFlash?
    var preferFlats: Bool
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text(language.t(.detectedNote))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
                Text(detected.midi.map {
                    PitchName.name(pitch: $0,
                                   preferFlats: preferFlats)
                } ?? "—")
                    .font(.title3.bold())
                    .foregroundColor(Theme.text)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(language.t(.expectedNotes))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
                Text(expected.isEmpty ? "—" : expected)
                    .font(.title3.bold())
                    .foregroundColor(Theme.playGreen)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Spacer()
            flashLabel
        }
    }

    @ViewBuilder
    private var flashLabel: some View {
        if let flash {
            switch flash.kind {
            case .correct(let timing):
                Label(timingLabel(timing),
                      systemImage: timing == .early
                          ? "arrow.left.circle.fill"
                          : timing == .late
                              ? "arrow.right.circle.fill"
                              : "checkmark.circle.fill")
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.playGreen)
            case .partial:
                Label(language.t(.partialNotes),
                      systemImage: "circle.lefthalf.filled")
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.chord)
            case .wrong(let midi):
                Label("\(language.t(.wrongNotes)) "
                      + PitchName.name(
                          pitch: midi,
                          preferFlats: preferFlats),
                      systemImage: "xmark.circle.fill")
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.judgeRed)
            case .missed:
                Label(language.t(.missedNotes),
                      systemImage: "minus.circle.fill")
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.judgeRed)
            }
        }
    }

    private func timingLabel(_ timing: JudgeTiming) -> String {
        switch timing {
        case .early: return language.t(.timingEarly)
        case .late: return language.t(.timingLate)
        case .onTime: return language.t(.timingOnTime)
        }
    }
}


/// Bottom-panel tab (跟弹 Play Along): judging, wait mode, tolerance
/// and session stats in one place, Yousician-style practice layout.
struct FollowPanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore

    private var feedback: FeedbackController { store.feedback }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: LayoutGrid.cardColumns,
                      alignment: .leading, spacing: LayoutGrid.gap) {
                FeedbackPanel(store: store, live: live)
                TakePanel(store: store, live: live)
                CalibrationPanel(store: store, live: live)
                PanelSection(title: language.t(.judgeTolerance)) {
                    Picker(language.t(.judgeTolerance),
                           selection: Binding(
                            get: { feedback.tolerance },
                            set: { feedback.tolerance = $0 })) {
                        Text(language.t(.toleranceStrict))
                            .tag(JudgeTolerance.strict)
                        Text(language.t(.toleranceStandard))
                            .tag(JudgeTolerance.standard)
                        Text(language.t(.toleranceRelaxed))
                            .tag(JudgeTolerance.relaxed)
                    }
                    .pickerStyle(.segmented)
                    .hoverTip(language.t(.tipJudgeTolerance))
                    Text(language.t(.feedbackHint))
                        .font(Theme.hint)
                        .foregroundColor(Theme.secondaryText)
                }
            }
            .padding(Theme.panelPadding)
        }
    }
}

/// Compact overlay on the score while feedback is enabled: streak,
/// accuracy, last verdict, and the wait-mode prompt with skip.
struct FeedbackHUD: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        let feedback = store.feedback
        if feedback.isEnabled {
            HStack(spacing: Theme.panelSpacing) {
                Label("\(feedback.stats.currentStreak)",
                      systemImage: "flame.fill")
                    .foregroundColor(feedback.stats.currentStreak >= 8
                                     ? Theme.chord : Theme.secondaryText)
                Text("\(Int((feedback.stats.accuracy * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundColor(Theme.text)
                if feedback.isWaiting {
                    Text(language.t(.waitingForNote))
                        .foregroundColor(Theme.playGreen)
                    Button(language.t(.skipNote)) {
                        feedback.skipWaiting()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else if let flash = feedback.flash {
                    flashText(flash)
                }
            }
            .font(Theme.sectionHeader)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Theme.panelAlt.opacity(0.92))
            .cornerRadius(Theme.panelRadius)
            .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
                .stroke(Theme.hairline, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func flashText(_ flash: FeedbackFlash) -> some View {
        switch flash.kind {
        case .correct(let timing):
            Text(timing == .early
                 ? "← \(language.t(.timingEarly))"
                 : timing == .late
                     ? "\(language.t(.timingLate)) →"
                     : "✓ \(language.t(.timingOnTime))")
                .foregroundColor(Theme.playGreen)
        case .partial:
            Text(language.t(.partialNotes))
                .foregroundColor(Theme.chord)
        case .wrong(let midi):
            Text("✗ " + PitchName.name(
                pitch: midi,
                preferFlats: store.preferFlats))
                .foregroundColor(Theme.judgeRed)
        case .missed:
            Text("✗ \(language.t(.missedNotes))")
                .foregroundColor(Theme.judgeRed)
        }
    }
}

/// End-of-practice settlement: accuracy, counts, streak, per-measure
/// scores and the per-song best.
struct FeedbackSettlementView: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .largeTitle)
    private var accuracySize: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: LayoutGrid.mediumGap) {
            Text(language.t(.settlementTitle))
                .font(.title3.bold())
                .foregroundColor(Theme.text)
            if let settlement = store.feedback.settlement {
                Text("\(settlement.songTitle) · \(settlement.trackName)")
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(1)
                HStack(alignment: .firstTextBaseline, spacing: LayoutGrid.groupGap) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(language.t(.accuracy))
                            .font(Theme.metadata)
                            .foregroundColor(Theme.secondaryText)
                        Text("\(Int((settlement.stats.accuracy * 100).rounded()))%")
                            .font(.system(size: accuracySize, weight: .bold,
                                          design: .rounded))
                            .foregroundColor(
                                settlement.stats.accuracy >= 0.8
                                    ? Theme.playGreen : Theme.text)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        countRow(language.t(.correctNotes),
                                 settlement.stats.correct,
                                 Theme.playGreen)
                        countRow(language.t(.partialNotes),
                                 settlement.stats.partial, Theme.chord)
                        countRow(language.t(.wrongNotes),
                                 settlement.stats.wrong, Theme.judgeRed)
                        countRow(language.t(.missedNotes),
                                 settlement.stats.missed, Theme.judgeRed)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        countRow(language.t(.maxStreak),
                                 settlement.stats.maxStreak, Theme.text)
                        countRow(language.t(.pointsLabel),
                                 settlement.stats.points, Theme.text)
                        countRow(language.t(.judgedNotes),
                                 settlement.stats.judged, Theme.text)
                    }
                    Spacer()
                }
                if settlement.isNewBest {
                    Label(language.t(.newBest),
                          systemImage: "trophy.fill")
                        .font(.callout.bold())
                        .foregroundColor(Theme.chord)
                } else if let best = settlement.best {
                    Text("\(language.t(.bestScore)) "
                         + "\(Int((best.accuracy * 100).rounded()))% · "
                         + "\(language.t(.maxStreak)) \(best.maxStreak)")
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.secondaryText)
                } else {
                    Text(language.t(.noBestYet))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.secondaryText)
                }
                Text(language.t(.perMeasureScore))
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.secondaryText)
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(settlement.stats.measureScores
                                    .sorted { $0.key < $1.key },
                                id: \.key) { entry in
                            measureRow(measure: entry.key,
                                       score: entry.value)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
            HStack {
                Button(language.t(.playAgain)) {
                    dismiss()
                    store.play(fromQuarter: 0)
                }
                .prominentAccentButton()
                Button(language.t(.close)) { dismiss() }
                    .buttonStyle(.bordered)
                Spacer()
            }
        }
        .padding(LayoutGrid.edge)
        .frame(minWidth: 380, minHeight: 420)
        .background(Theme.background)
    }

    private func countRow(_ label: String, _ value: Int,
                          _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
            Text("\(value)")
                .font(.callout.bold().monospacedDigit())
                .foregroundColor(color)
        }
    }

    private func measureRow(measure: Int, score: Double) -> some View {
        // Sanitize: NaN/inf score would trap Int(score) below and
        // produce invalid frame geometry.
        let safeScore = score.isFinite ? max(0, min(100, score)) : 0
        return HStack(spacing: LayoutGrid.gap) {
            Text("\(measure + 1)")
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
                .frame(width: 36, alignment: .trailing)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: Theme.smallRadius)
                        .fill(Theme.panel)
                    RoundedRectangle(cornerRadius: Theme.smallRadius)
                        .fill(safeScore >= 80 ? Theme.playGreen
                              : safeScore >= 50 ? Theme.chord
                              : Theme.judgeRed)
                        .frame(width: (geometry.size.width.isFinite
                            ? max(0, geometry.size.width) : 0)
                            * CGFloat(safeScore / 100))
                }
            }
            .frame(height: 10)
            Text("\(Int(safeScore.rounded()))")
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundColor(Theme.text)
                .frame(width: 32, alignment: .trailing)
        }
    }
}

// MARK: - Recording take panel (DI + wet, punch-in/out)

/// Record a take against the score: DI (dry, re-ampable) and
/// wet (monitor chain as heard) WAV pair in ~/Music/InstPro
/// Takes. With punch enabled the loop region gates recording
/// (silence outside, timeline stays aligned, loop passes
/// append as segments); without it the whole take records.
struct TakePanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore
    @State private var punchToLoop = true

    var body: some View {
        PanelSection(title: bi(language, "录音 Take", "Record Take")) {
            if !live.isMonitoring {
                Text(language.t(.feedbackNeedsMonitor))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.chord)
            }
            Toggle(bi(language, "Punch 到循环段",
                      "Punch to loop region"),
                   isOn: $punchToLoop)
                .disabled(live.isRecordingTake)
            if punchToLoop && !store.loopEnabled {
                Text(bi(language,
                        "未开启循环：将整段录音。先在谱面拖选小节开启循环再 punch。",
                        "Loop is off: the whole take will record. Drag-select measures to set a loop first."))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
            }
            HStack(spacing: LayoutGrid.gap) {
                if live.isRecordingTake {
                    Button {
                        live.stopTake()
                    } label: {
                        Label(bi(language, "停止", "Stop"),
                              systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text(live.takePunchActive
                         ? bi(language, "● 录音中",
                              "● Recording")
                         : bi(language, "○ 等待 punch-in…",
                              "○ Waiting for punch-in…"))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(live.takePunchActive
                                         ? Theme.muteRed
                                         : Theme.secondaryText)
                } else {
                    Button {
                        startTake()
                    } label: {
                        Label(bi(language, "录音", "Record"),
                              systemImage: "record.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!live.isMonitoring)
                    Text(bi(language, "DI + 湿声双轨",
                            "DI + wet pair"))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
                Spacer()
            }
            if let error = live.takeError {
                Text(error)
                    .font(Theme.hint)
                    .foregroundColor(Theme.muteRed)
            }
            if let take = live.lastTake {
                takeSummary(take)
            }
            Text(bi(language,
                    "保存在 ~/Music/InstPro Takes；切换设备/音色会结束当前 take。iOS 暂无湿声轨（静音）。",
                    "Saved to ~/Music/InstPro Takes; changing device/preset ends the take. Wet track is silent on iOS for now."))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
        }
        .font(Theme.controlLabelSmall)
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func startTake() {
        var punchIn: Double?
        var punchOut: Double?
        if punchToLoop && store.loopEnabled {
            punchIn = store.measureStarts[safe:
                store.loopStartMeasure] ?? 0
            punchOut = store.measureStarts[safe:
                store.loopEndMeasure + 1]
                ?? store.cachedTotalQuarters
        }
        live.startTake(punchInQuarter: punchIn,
                       punchOutQuarter: punchOut)
    }

    @ViewBuilder
    private func takeSummary(_ take: TakeInfo) -> some View {
        let seconds = take.durationSeconds
        Text(bi(language,
                "上条 take：\(String(format: "%.1f", seconds)) 秒 · \(take.punchSegments.count) 段 punch"
                    + (take.droppedFrames > 0
                       ? " · 丢帧 \(take.droppedFrames)" : ""),
                "Last take: \(String(format: "%.1f", seconds)) s · \(take.punchSegments.count) punch segment(s)"
                    + (take.droppedFrames > 0
                       ? " · dropped \(take.droppedFrames) frames"
                       : "")))
            .font(Theme.metadata)
            .foregroundColor(take.droppedFrames > 0
                             ? Theme.warningAmber
                             : Theme.secondaryText)
        TakeWaveform(peaks: take.diPeaks,
                     segments: take.punchSegments,
                     frameCount: take.frameCount)
            .frame(height: 36)
        HStack(spacing: LayoutGrid.gap) {
            Button {
                live.playTake(wet: true)
            } label: {
                Label(bi(language, "回听湿声", "Play wet"),
                      systemImage: live.playingTakeWet == true
                          ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button {
                live.playTake(wet: false)
            } label: {
                Label(bi(language, "回听 DI", "Play DI"),
                      systemImage: live.playingTakeWet == false
                          ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            #if os(macOS)
            Button(bi(language, "在访达中显示", "Reveal in Finder")) {
                NSWorkspace.shared
                    .activateFileViewerSelecting([take.wetURL])
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            #endif
            Spacer()
        }
    }
}

/// DI peak strip; punch segments are tinted, punch-out silence
/// stays flat gray so the recorded passes are visible at a
/// glance.
private struct TakeWaveform: View {
    var peaks: [Float]
    var segments: [ClosedRange<Int64>]
    var frameCount: Int64

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty, size.width > 0,
                  size.height > 0 else { return }
            let barCount = max(1, Int(size.width / 3))
            let barWidth = size.width / CGFloat(barCount)
            for bar in 0..<barCount {
                let start = bar * peaks.count / barCount
                let end = max(start + 1,
                              (bar + 1) * peaks.count / barCount)
                var peak: Float = 0
                for index in start..<min(end, peaks.count) {
                    peak = max(peak, peaks[index])
                }
                let height = max(
                    1, CGFloat(min(1, peak)) * size.height)
                let frame = frameCount > 0
                    ? Int64(Double(bar) / Double(barCount)
                            * Double(frameCount))
                    : 0
                let inPunch = segments.contains {
                    $0.contains(frame)
                }
                let rect = CGRect(
                    x: CGFloat(bar) * barWidth,
                    y: (size.height - height) / 2,
                    width: max(1, barWidth - 1),
                    height: height)
                context.fill(
                    Path(rect),
                    with: .color(inPunch
                                 ? Theme.accentOrange
                                 : Theme.faderFill))
            }
        }
        .background(Theme.controlBar)
        .cornerRadius(Theme.smallRadius)
    }
}

// MARK: - Calibration wizard (level + latency, basic)

/// Three steps sharing one result: 1) play your loudest and
/// capture the peak, gain is suggested toward -18 dBFS;
/// 2) device-reported latency + buffer seed the judge
/// compensation; 3) manual slider override (drivers do not
/// always report truthfully, so the estimate never locks).
struct CalibrationPanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore
    @State private var capturing = false

    private var feedback: FeedbackController { store.feedback }

    var body: some View {
        PanelSection(title: bi(language, "延迟/电平校准",
                               "Latency / Level Calibration")) {
            if !live.isMonitoring {
                Text(language.t(.feedbackNeedsMonitor))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.chord)
            }
            // Step 1: level.
            Text(bi(language, "1. 电平：用最大力度弹几下",
                    "1. Level: play your loudest a few times"))
                .font(Theme.sectionHeader)
                .foregroundColor(Theme.text)
            HStack(spacing: LayoutGrid.gap) {
                Button(capturing
                       ? bi(language, "停止捕获", "Stop capture")
                       : bi(language, "开始捕获峰值",
                            "Capture peak")) {
                    capturing.toggle()
                    if capturing {
                        live.beginLevelCapture()
                    } else {
                        live.endLevelCapture()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!live.isMonitoring)
                Text(peakLabel)
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
                Spacer()
            }
            if let peak = live.capturedPeakDbFS {
                if peak < -30 {
                    Text(bi(language,
                            "峰值太低：先调高声卡输入增益，软件增益最多 +6 dB 补不回来。",
                            "Peak too low: raise the interface input gain first; software gain adds at most +6 dB."))
                        .font(Theme.hint)
                        .foregroundColor(Theme.warningAmber)
                }
                if let suggested = live.suggestedInputGain {
                    HStack(spacing: LayoutGrid.gap) {
                        Button(bi(language,
                                  "应用增益 → -18 dBFS",
                                  "Apply gain → -18 dBFS")) {
                            live.inputGain = suggested
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Text(String(format: "%.2f → %.2f",
                                    live.inputGain, suggested))
                            .font(Theme.metadata.monospacedDigit())
                            .foregroundColor(Theme.secondaryText)
                        Spacer()
                    }
                }
            }
            // Step 2: latency estimate.
            Text(bi(language, "2. 延迟：设备报告值 + 缓冲",
                    "2. Latency: device report + buffer"))
                .font(Theme.sectionHeader)
                .foregroundColor(Theme.text)
            if let estimate = live.latencyEstimate() {
                Text(latencyLabel(estimate))
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
                HStack(spacing: LayoutGrid.gap) {
                    Button(bi(language,
                              "应用到判定补偿",
                              "Apply to judge compensation")) {
                        feedback.applyCalibration(
                            latencyMs:
                                estimate.suggestedCompensationMs,
                            peakDbFS: live.capturedPeakDbFS,
                            deviceName: inputDeviceName)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text(String(
                        format: "→ %.0f ms",
                        estimate.suggestedCompensationMs))
                        .font(Theme.metadata.monospacedDigit())
                        .foregroundColor(Theme.secondaryText)
                    Spacer()
                }
                if !estimate.deviceReported {
                    Text(bi(language,
                            "设备未报告延迟，仅按缓冲估算；请用下方滑杆按判定早/晚微调。",
                            "Device reported no latency; buffer-only estimate. Fine-tune with the slider below."))
                        .font(Theme.hint)
                        .foregroundColor(Theme.warningAmber)
                }
            } else {
                Text(bi(language, "开启监听后显示估算值。",
                        "Start monitoring to see the estimate."))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
            }
            // Step 3: manual override.
            Text(bi(language, "3. 手动微调（兜底）",
                    "3. Manual fine-tune (override)"))
                .font(Theme.sectionHeader)
                .foregroundColor(Theme.text)
            LabeledSlider(
                label: language.t(.latencyCompensation),
                value: Binding(
                    get: { feedback.latencyCompensationMs },
                    set: { feedback.latencyCompensationMs = $0 }),
                range: 0...120, format: "%.0f")
            if let record = feedback.lastCalibration {
                Text(bi(language,
                        "上次校准：\(record.deviceName) · \(String(format: "%.0f", record.latencyMs)) ms",
                        "Last calibration: \(record.deviceName) · \(String(format: "%.0f", record.latencyMs)) ms"))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
            }
        }
        .font(Theme.controlLabelSmall)
        .controlSize(.small)
        .onDisappear {
            if capturing {
                capturing = false
                live.endLevelCapture()
            }
        }
    }

    private var peakLabel: String {
        guard let peak = live.capturedPeakDbFS else {
            return bi(language, "峰值 — dBFS（目标 -18）",
                      "Peak — dBFS (target -18)")
        }
        return String(format: "%.1f dBFS", peak)
            + bi(language, "（目标 -18）", " (target -18)")
    }

    private var inputDeviceName: String {
        live.inputDevices.first { $0.id == live.selectedInputID }?
            .name ?? live.selectedInputID
    }

    private func latencyLabel(_ estimate: LatencyEstimate)
        -> String {
        bi(language,
           "输入 \(f(estimate.inputMs)) + 缓冲 \(f(estimate.bufferMs))×2 + 输出 \(f(estimate.outputMs)) ms，往返约 \(f(estimate.roundTripMs)) ms",
           "In \(f(estimate.inputMs)) + buffer \(f(estimate.bufferMs))×2 + out \(f(estimate.outputMs)) ms, round trip ≈ \(f(estimate.roundTripMs)) ms")
    }

    private func f(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
