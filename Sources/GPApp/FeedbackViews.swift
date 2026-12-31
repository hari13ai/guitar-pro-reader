import SwiftUI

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
