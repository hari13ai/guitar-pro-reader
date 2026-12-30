import SwiftUI

// MARK: - Shared bits

/// Reliable hover tooltip: SwiftUI .help on macOS waits ~2s and is
/// easily missed (user reported no tooltips at all), so icon buttons
/// use this custom bubble after a short hover delay instead.
struct HoverTip: ViewModifier {
    var text: String
    @State private var shown = false
    @State private var task: Task<Void, Never>?
    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                task?.cancel()
                if hovering {
                    task = Task {
                        try? await Task.sleep(
                            nanoseconds: 350_000_000)
                        if !Task.isCancelled { shown = true }
                    }
                } else {
                    shown = false
                }
            }
            .overlay(alignment: .bottom) {
                if shown, !text.isEmpty {
                    Text(text)
                        .font(.caption2)
                        .foregroundStyle(Theme.text)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 180)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Theme.panelAlt)
                        .cornerRadius(Theme.controlRadius)
                        .overlay(RoundedRectangle(
                            cornerRadius: Theme.controlRadius)
                            .stroke(Theme.hairline, lineWidth: 1))
                        .shadow(radius: 4)
                        .offset(y: 34)
                        .allowsHitTesting(false)
                        .zIndex(100)
                }
            }
    }
}

extension View {
    func hoverTip(_ text: String) -> some View {
        modifier(HoverTip(text: text))
    }
}

/// Flat inspector-style group: small-caps header, #2c2c2c fill,
/// hairline border, small radius — no saturated card colors.
struct PanelSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.panelPadding)
        .panelCard()
    }
}

/// Small square M/S toggle used by the track list and mixer strips.
/// Mute lights red, solo lights amber (the two Logic conventions);
/// everything else in the chrome stays gray/blue/green.
struct MSButton: View {
    var label: String
    var isOn: Bool
    var onColor: Color
    var accessibility: String
    var help: String? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.caption2.bold())
                .foregroundStyle(isOn ? Color.white : Theme.secondaryText)
                .frame(width: 20, height: 18)
                .background(isOn ? onColor : Theme.panelAlt)
                .cornerRadius(Theme.controlRadius)
                .overlay(RoundedRectangle(
                    cornerRadius: Theme.controlRadius)
                    .stroke(Theme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
        .hoverTip(help ?? accessibility)
    }
}

struct LabeledSlider: View {
    var label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format: String = "%.2f"
    var onCommit: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
                .frame(width: 80, alignment: .leading)
            Slider(value: $value, in: range) { editing in
                if !editing { onCommit?() }
            }
            Text(String(format: format, value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

// MARK: - Tone panel

struct TonePanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    var onLoadLibrary: () -> Void

    private var trackIndex: Int { store.selectedTrackIndex }
    private var tone: ToneSettings { store.tone(for: trackIndex) }

    private func update(_ change: (inout ToneSettings) -> Void) {
        var updated = tone
        change(&updated)
        store.setTone(updated, for: trackIndex)
    }

    private func binding(_ keyPath: WritableKeyPath<ToneSettings, Double>)
        -> Binding<Double> {
        Binding(get: { tone[keyPath: keyPath] },
                set: { value in update { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.panelSpacing) {
                PanelSection(title: language.t(.toneTab)) {
                    if let track = store.selectedTrack {
                        Text(track.name)
                            .font(.subheadline.bold())
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .hoverTip(track.name)
                    }
                    Picker(language.t(.preset), selection: Binding(
                        get: { tone.kind },
                        set: { kind in
                            var preset = ToneSettings.preset(kind: kind)
                            preset.source = tone.source
                            store.setTone(preset, for: trackIndex)
                        })) {
                        ForEach(store.selectedTrack?.isPercussion == true
                                ? [.drums]
                                : ToneKind.allCases.filter { $0 != .drums },
                                id: \.self) { kind in
                            Text(language.t(kind.localizationKey)).tag(kind)
                        }
                    }
                    Picker(language.t(.pickup), selection: Binding(
                        get: { tone.pickup },
                        set: { pickup in update { $0.pickup = pickup } })) {
                        Text(language.t(.pickupNeck)).tag(Pickup.neck)
                        Text(language.t(.pickupMiddle)).tag(Pickup.middle)
                        Text(language.t(.pickupBridge)).tag(Pickup.bridge)
                    }
                    .pickerStyle(.menu)
                    LabeledSlider(label: language.t(.gain),
                                  value: binding(\.gain), range: 0...1.5)
                    LabeledSlider(label: language.t(.brightness),
                                  value: binding(\.brightness), range: 0...1)
                    LabeledSlider(label: language.t(.decay),
                                  value: binding(\.decay), range: 0.2...2)
                    LabeledSlider(label: language.t(.drive),
                                  value: binding(\.drive), range: 0...1)
                    LabeledSlider(label: language.t(.chorus),
                                  value: binding(\.chorus), range: 0...1)
                    LabeledSlider(label: language.t(.reverb),
                                  value: binding(\.reverb), range: 0...0.6)
                    LabeledSlider(label: language.t(.delayMix),
                                  value: binding(\.delayMix), range: 0...0.6)
                    LabeledSlider(label: language.t(.delayTime),
                                  value: binding(\.delayTime), range: 0.05...1,
                                  format: "%.2fs")
                    Text(language.t(.toneNote))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                }
                PanelSection(title: language.t(.soundSource)) {
                    Picker(language.t(.soundSource), selection: Binding(
                        get: { sourceTag },
                        set: { tag in setSource(tag) })) {
                        Text(language.t(.sourceBundled)).tag("bundled")
                        Text(language.t(.sourceSynth)).tag("synth")
                        if store.samples.isBankLoaded {
                            Text(language.t(.sourceGpBank)).tag("gp")
                        }
                    }
                    .pickerStyle(.menu)
                    if store.samples.isBankLoaded {
                        Picker(language.t(.currentTrackInstrument),
                               selection: Binding(
                                get: { currentSetId },
                                set: { setId in
                                    update { $0.source = .gpBank(setId: setId) }
                                })) {
                            ForEach(store.samples.sortedSets) { set in
                                Text(set.name.isEmpty ? set.id : set.name)
                                    .tag(set.id)
                            }
                        }
                        Text("\(language.t(.gpLibraryLoaded)): "
                             + "\(store.samples.librarySummary.folder ?? "")"
                             + " · \(store.samples.librarySummary.banks) bank · "
                             + "\(store.samples.librarySummary.sets) set")
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Button(language.t(.loadGpLibrary)) { onLoadLibrary() }
                    Text(language.t(.gpLibraryHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    Text(language.t(.bundledSamples))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                }
                PluginPanelSection(store: store)
            }
            .padding(Theme.panelPadding)
        }
    }

    private var sourceTag: String {
        switch tone.source {
        case .bundled: return "bundled"
        case .synth: return "synth"
        case .gpBank: return "gp"
        }
    }

    private var currentSetId: String {
        if case .gpBank(let setId) = tone.source { return setId }
        return store.samples.sortedSets.first?.id ?? ""
    }

    private func setSource(_ tag: String) {
        switch tag {
        case "synth":
            update { $0.source = .synth }
        case "gp":
            let setId = store.samples.autoAssignSetId(
                kind: tone.kind,
                trackName: store.selectedTrack?.name ?? "")
                ?? store.samples.sortedSets.first?.id ?? ""
            if !setId.isEmpty {
                update { $0.source = .gpBank(setId: setId) }
            }
        default:
            update { $0.source = .bundled }
        }
    }
}

// MARK: - Audio Unit plugins (inspector, under Tone)

/// Plugin host UI: master/monitor AU effect chains and the current
/// track's AU instrument. Scanning starts when this section first
/// appears; slot state (bypass, preset fullState) persists via
/// PluginHost.
struct PluginPanelSection: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject private var plugins: PluginHost
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _plugins = ObservedObject(wrappedValue: store.plugins)
    }

    var body: some View {
        PanelSection(title: language.t(.pluginsTitle)) {
            Text(language.t(.pluginHint))
                .font(.caption2)
                .foregroundColor(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if plugins.hasScanned,
               plugins.availableEffects.isEmpty,
               plugins.availableInstruments.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(language.t(.pluginScanning))
                        .font(.caption2)
                        .foregroundColor(Theme.secondaryText)
                }
            }
            chainView(kind: .master,
                      title: language.t(.pluginMasterChain))
            chainView(kind: .monitor,
                      title: language.t(.pluginMonitorChain))
            trackInstrumentView
        }
        .onAppear { plugins.scanIfNeeded() }
    }

    private func chainView(kind: PluginChainKind,
                           title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.bold())
                .foregroundColor(Theme.text)
            let slots = plugins.slots(kind: kind)
            if slots.isEmpty {
                Text(language.t(.pluginNone))
                    .font(.caption2)
                    .foregroundColor(Theme.secondaryText)
            }
            ForEach(slots) { slot in
                slotRow(slot: slot, kind: kind)
            }
            Menu {
                ForEach(groupedEffects, id: \.manufacturer) { group in
                    Menu(group.manufacturer) {
                        ForEach(group.effects) { descriptor in
                            Button(descriptor.name) {
                                plugins.addEffect(descriptor, kind: kind)
                            }
                        }
                    }
                }
            } label: {
                Text(language.t(.pluginAddEffect))
                    .font(.caption)
            }
            .disabled(plugins.availableEffects.isEmpty)
        }
    }

    private var groupedEffects:
        [(manufacturer: String, effects: [PluginDescriptor])] {
        Dictionary(grouping: plugins.availableEffects,
                   by: \.manufacturerName)
            .map { (manufacturer: $0.key, effects: $0.value) }
            .sorted { $0.manufacturer < $1.manufacturer }
    }

    private var trackInstrumentView: some View {
        let trackIndex = store.selectedTrackIndex
        let current = plugins.trackSlot(trackIndex: trackIndex)
        return VStack(alignment: .leading, spacing: 6) {
            Text(language.t(.pluginTrackInstrument))
                .font(.caption.bold())
                .foregroundColor(Theme.text)
            Menu {
                Button(language.t(.pluginInstrumentNone)) {
                    plugins.setTrackInstrument(nil,
                                               trackIndex: trackIndex)
                    store.scheduleRestartIfPlaying()
                }
                ForEach(groupedInstruments, id: \.manufacturer) { group in
                    Menu(group.manufacturer) {
                        ForEach(group.instruments) { descriptor in
                            Button(descriptor.name) {
                                plugins.setTrackInstrument(
                                    descriptor, trackIndex: trackIndex)
                                store.scheduleRestartIfPlaying()
                            }
                        }
                    }
                }
            } label: {
                Text(current?.descriptor.name
                     ?? language.t(.pluginInstrumentNone))
                    .font(.caption)
                    .lineLimit(1)
            }
            if let current {
                slotRow(slot: current, kind: .track)
            }
        }
    }

    private var groupedInstruments:
        [(manufacturer: String, instruments: [PluginDescriptor])] {
        Dictionary(grouping: plugins.availableInstruments,
                   by: \.manufacturerName)
            .map { (manufacturer: $0.key, instruments: $0.value) }
            .sorted { $0.manufacturer < $1.manufacturer }
    }

    private func slotRow(slot: PluginSlot,
                         kind: PluginChainKind) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.descriptor.name)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text(slot.descriptor.manufacturerName)
                        .font(.caption2)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !slot.isLoaded, slot.errorMessage == nil {
                    ProgressView().controlSize(.small)
                    Text(language.t(.pluginLoading))
                        .font(.caption2)
                        .foregroundColor(Theme.secondaryText)
                }
                Toggle(language.t(.pluginBypass), isOn: Binding(
                    get: { slot.bypassed },
                    set: { plugins.setBypassed($0, slot: slot,
                                               kind: kind) }))
                    .font(.caption2)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize()
            }
            if let error = slot.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(Theme.judgeRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button(language.t(.pluginOpenUI)) {
                    plugins.openPluginUI(slot: slot, kind: kind)
                }
                .disabled(!slot.isLoaded)
                Button(language.t(.pluginSaveState)) {
                    plugins.saveState(slot: slot, kind: kind)
                }
                .disabled(!slot.isLoaded)
                Spacer()
                Button(language.t(.pluginRemove), role: .destructive) {
                    plugins.removeSlot(slot, kind: kind)
                    if kind == .track {
                        store.scheduleRestartIfPlaying()
                    }
                }
            }
            .font(.caption2)
            .buttonStyle(.plain)
            .foregroundColor(Theme.selection)
            genericParameters(slot: slot)
        }
        .padding(8)
        .insetCard()
    }

    /// Generic AU parameter sliders, for units without a custom
    /// view (and as a quick-edit fallback for those with one).
    @ViewBuilder
    private func genericParameters(slot: PluginSlot) -> some View {
        let parameters = plugins.unit(for: slot)?.auAudioUnit
            .parameterTree?.allParameters ?? []
        if slot.isLoaded, !parameters.isEmpty {
            DisclosureGroup(language.t(.pluginGenericParams)) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(parameters.prefix(64)),
                            id: \.address) { parameter in
                        HStack(spacing: 8) {
                            Text(parameter.displayName)
                                .font(.caption2)
                                .foregroundColor(Theme.secondaryText)
                                .frame(width: 96, alignment: .leading)
                                .lineLimit(1)
                            Slider(
                                value: Binding(
                                    get: { Double(parameter.value) },
                                    set: {
                                        parameter.value = Float($0)
                                    }),
                                in: Double(parameter.minValue)
                                    ... Double(parameter.maxValue))
                                .controlSize(.mini)
                            Text(String(format: "%.2f",
                                        parameter.value))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(Theme.text)
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption2)
            .foregroundColor(Theme.secondaryText)
        }
    }
}

// MARK: - Edit panel

struct EditPanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    @State private var titleDraft: String = ""

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.panelSpacing) {
                PanelSection(title: language.t(.editTitle)) {
                    Text(language.selectionLabel(
                        measure: store.selection.measureIndex + 1,
                        beat: store.selection.beatIndex + 1)
                         + " · " + language.t(.voice)
                         + " \(store.selection.voiceIndex + 1)")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                    if let note = store.selectedNote {
                        Text(language.stringFretLabel(string: note.string,
                                                      fret: note.fret))
                            .font(.headline)
                            .foregroundStyle(Theme.selection)
                        Stepper("\(language.t(.fret)): \(note.fret)",
                                value: Binding(
                                    get: { note.fret },
                                    set: { store.setSelectedNoteFret($0) }),
                                in: 0...36)
                        Stepper("\(language.t(.string)): \(note.string)",
                                value: Binding(
                                    get: { note.string },
                                    set: { store.setSelectedNoteString($0) }),
                                in: 1...(store.selectedTrack?.stringCount ?? 6))
                        Button(language.t(.deleteNote), role: .destructive) {
                            store.deleteSelectedNote()
                        }
                    } else {
                        Text(language.t(.selectNoteHint))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                        Button(language.t(.addNote)) {
                            store.addNote(string: store.selection.string,
                                          fret: 0)
                        }
                    }
                    if let beat = store.selectedBeat {
                        Picker(language.t(.duration), selection: Binding(
                            get: { beat.duration },
                            set: { store.setSelectedBeatDuration($0) })) {
                            ForEach(NoteDuration.allCases, id: \.self) { duration in
                                Text(durationLabel(duration)).tag(duration)
                            }
                        }
                        Stepper("\(language.t(.dots)): \(beat.dots)",
                                value: Binding(
                                    get: { beat.dots },
                                    set: { store.setSelectedBeatDots($0) }),
                                in: 0...2)
                        Toggle(language.t(.rest), isOn: Binding(
                            get: { beat.isRest },
                            set: { _ in store.toggleSelectedBeatRest() }))
                    }
                }
                PanelSection(title: language.t(.techniques)) {
                    let techniques: [(Technique, LKey)] = [
                        (.hammerOn, .techHammerOn), (.pullOff, .techPullOff),
                        (.slide, .techSlide), (.vibrato, .techVibrato),
                        (.palmMute, .techPalmMute), (.deadNote, .techDead),
                        (.letRing, .techLetRing), (.harmonic, .techHarmonic),
                        (.bend, .techBend), (.ghostNote, .techGhost),
                        (.accentuated, .techAccent), (.tie, .techTie),
                        (.staccato, .techStaccato),
                    ]
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 86))],
                              spacing: 6) {
                        ForEach(techniques, id: \.1) { technique, key in
                            let active = store.selectedNote?
                                .techniques.contains(technique) ?? false
                            Button(language.t(key)) {
                                store.toggleTechnique(technique)
                            }
                            .buttonStyle(.bordered)
                            .tint(active ? Theme.selectionBlue : Theme.secondaryText)
                            .disabled(store.selectedNote == nil)
                        }
                    }
                    if let note = store.selectedNote {
                        LabeledSlider(
                            label: language.t(.bendAmount),
                            value: Binding(
                                get: { note.bendSemitones },
                                set: { store.setBendSemitones($0) }),
                            range: 0...4, format: "%.1f")
                        Text(language.t(.semitones))
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                PanelSection(title: language.t(.editKeyboard)) {
                    Text(language.t(.editKeyboardHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    Toggle(language.t(.writeFromFretboard),
                           isOn: $store.writeFromFretboard)
                    Text(language.t(.writeFromFretboardHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    HStack {
                        Button(language.t(.copySelection)) {
                            store.copySelection()
                        }
                        Button(language.t(.cutSelection)) {
                            store.cutSelection()
                        }
                        Button(language.t(.pasteSelection)) {
                            store.pasteSelection()
                        }
                        .disabled(!store.hasClipboard)
                    }
                    if store.measureIssues.isEmpty {
                        Text(language.t(.measureIssuesNone))
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    } else {
                        Text(language.t(.measureIssues) + ": "
                             + "\(store.measureIssues.count)")
                            .font(.caption)
                            .foregroundStyle(Color(red: 0.85, green: 0.45,
                                                   blue: 0.42))
                        ForEach(Array(store.measureIssues.prefix(6)
                            .enumerated()), id: \.offset) { _, issue in
                            Text("\(language.t(.measures)) "
                                 + "\(issue.measureIndex + 1) · "
                                 + language.t(issue.isTooLong
                                              ? .measureTooLong
                                              : .measureTooShort)
                                 + " (\(String(format: "%.2f", issue.actualQuarters))"
                                 + " / \(String(format: "%.2f", issue.expectedQuarters)))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.secondaryText)
                        }
                        Button(language.t(.jumpToIssue)) {
                            store.jumpToFirstIssue()
                        }
                    }
                }
                PanelSection(title: language.t(.editTitle)) {
                    HStack {
                        Button(language.t(.insertBeat)) {
                            store.insertBeatAfterSelection()
                        }
                        Button(language.t(.deleteBeat)) {
                            store.deleteSelectedBeat()
                        }
                    }
                    HStack {
                        Button(language.t(.insertMeasure)) {
                            store.addMeasureAfterSelection()
                        }
                        Button(language.t(.deleteMeasure)) {
                            store.deleteSelectedMeasure()
                        }
                    }
                    HStack {
                        Button(language.t(.undo)) { store.undo() }
                            .disabled(!store.canUndo)
                        Button(language.t(.redo)) { store.redo() }
                            .disabled(!store.canRedo)
                    }
                }
                PanelSection(title: language.t(.scoreInfo)) {
                    TextField(language.t(.scoreTitleField), text: $titleDraft,
                              onCommit: {
                                  if titleDraft != store.score.title {
                                      store.setTitle(titleDraft)
                                  }
                              })
                        .textFieldStyle(.roundedBorder)
                        .onAppear { titleDraft = store.score.title }
                        .onChange(of: store.score.title) { titleDraft = $0 }
                    Stepper("\(language.t(.tempoBpm)): "
                            + "\(Int(store.score.tempo.rounded()))",
                            value: Binding(
                                get: { store.score.tempo },
                                set: { store.setTempo($0) }),
                            in: 30...300, step: 1)
                }
            }
            .padding(Theme.panelPadding)
        }
    }

    private func durationLabel(_ duration: NoteDuration) -> String {
        switch duration {
        case .whole: return language.t(.durationWhole)
        case .half: return language.t(.durationHalf)
        case .quarter: return language.t(.durationQuarter)
        case .eighth: return language.t(.durationEighth)
        case .sixteenth: return language.t(.durationSixteenth)
        case .thirtySecond: return language.t(.durationThirtySecond)
        case .sixtyFourth: return language.t(.durationSixtyFourth)
        }
    }
}

// MARK: - Practice / live panel

struct LivePanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore

    private var outputHintKey: LKey {
        #if os(iOS)
        return .outputHintIOS
        #else
        return .outputHintMac
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.panelSpacing) {
                PanelSection(title: language.t(.liveTitle)) {
                    Picker(language.t(.inputDevice),
                           selection: $live.selectedInputID) {
                        ForEach(live.inputDevices) { device in
                            Text("\(device.name) (\(device.inputChannels)ch)")
                                .tag(device.id)
                        }
                    }
                    .onChange(of: live.selectedInputID) { _ in
                        live.restartIfMonitoring()
                    }
                    if live.inputDevices.isEmpty {
                        Text(language.t(.noInputDevice))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Picker(language.t(.inputChannel),
                           selection: $live.inputChannel) {
                        Text(language.t(.channelMono)).tag(0)
                        ForEach(1...live.selectableInputChannels,
                                id: \.self) { channel in
                            Text(channel == 1
                                 ? language.t(.channel1)
                                 : channel == 2
                                     ? language.t(.channel2)
                                     : language.channelLabel(channel))
                                .tag(channel)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: live.inputChannel) { _ in
                        live.restartIfMonitoring()
                    }
                    // Custom binding: routing changes only when the
                    // user picks a device. refreshDevices() on tab
                    // appear assigns selectedOutputID directly and
                    // must not reroute playback (that silenced all
                    // sound when the first listed device was not
                    // the one the user was listening to).
                    Picker(language.t(.outputDevice),
                           selection: Binding(
                            get: { live.selectedOutputID },
                            set: { id in
                                live.selectedOutputID = id
                                #if os(macOS)
                                if let device = live.outputDevices
                                    .first(where: { $0.id == id }) {
                                    store.playback.setOutputDevice(
                                        device.coreAudioID)
                                }
                                #endif
                                live.restartIfMonitoring()
                            })) {
                        ForEach(live.outputDevices) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    Text(language.t(outputHintKey))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    HStack {
                        Button(live.isMonitoring
                               ? language.t(.stopMonitor)
                               : language.t(.startMonitor)) {
                            live.toggleMonitoring()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.playGreen)
                        .disabled(live.isStarting)
                        Button(language.t(.authorizeDevices)) {
                            live.refreshDevices()
                            store.toastMessage = language.t(.deviceListUpdated)
                        }
                    }
                    if live.permissionDenied {
                        Text(language.t(.micDenied))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Text(language.t(.monitorHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    HStack(spacing: 8) {
                        Text(language.t(.inputLevel))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                        LevelBar(level: live.inputLevel)
                    }
                }
                PanelSection(title: language.t(.monitorPreset)) {
                    Picker(language.t(.monitorPreset),
                           selection: $live.preset) {
                        Text(language.t(.presetClean))
                            .tag(LiveAudioController.MonitorPreset.clean)
                        Text(language.t(.presetCrunch))
                            .tag(LiveAudioController.MonitorPreset.crunch)
                        Text(language.t(.presetLead))
                            .tag(LiveAudioController.MonitorPreset.lead)
                        Text(language.t(.presetAcoustic))
                            .tag(LiveAudioController.MonitorPreset.acoustic)
                        Text(language.t(.presetBypass))
                            .tag(LiveAudioController.MonitorPreset.bypass)
                    }
                    .pickerStyle(.menu)
                    .onChange(of: live.preset) { _ in
                        live.restartIfMonitoring()
                    }
                    LabeledSlider(label: language.t(.inputGain),
                                  value: $live.inputGain, range: 0...2,
                                  onCommit: { live.applyMix() })
                    LabeledSlider(label: language.t(.noiseGate),
                                  value: $live.gateThreshold,
                                  range: 0...0.1, format: "%.3f")
                    LabeledSlider(label: language.t(.guitarVolume),
                                  value: $live.guitarVolume, range: 0...1.5,
                                  onCommit: { live.applyMix() })
                    LabeledSlider(label: language.t(.accompanimentVolume),
                                  value: $store.accompanimentVolume,
                                  range: 0...1.5)
                    LabeledSlider(label: language.t(.reverb),
                                  value: $live.reverbMix, range: 0...0.8,
                                  onCommit: { live.restartIfMonitoring() })
                    LabeledSlider(label: language.t(.delayMix),
                                  value: $live.delayMix, range: 0...0.8,
                                  onCommit: { live.restartIfMonitoring() })
                    LabeledSlider(label: language.t(.delayTime),
                                  value: $live.delayTime, range: 0.05...1,
                                  format: "%.2fs",
                                  onCommit: { live.restartIfMonitoring() })
                }
                FeedbackPanel(store: store, live: live)
                PanelSection(title: language.t(.tuner)) {
                    tunerView
                    Text(language.t(.tunerHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    Text(language.t(.standardTuning))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    Text(language.t(.latencyHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .padding(Theme.panelPadding)
        }
        .onAppear { live.refreshDevices() }
    }

    private var tunerView: some View {
        let frequency = live.detectedFrequency
        let midi = frequency.map { 69 + 12 * log2($0 / 440) }
        let nearest = midi.map { Int($0.rounded()) }
        let cents = midi.flatMap { value in
            nearest.map { Int(((value - Double($0)) * 100).rounded()) }
        }
        let flat = PitchName.preferFlats(score: store.score)
        let stringNames: [(Int, String)] = [
            (40, "6"), (45, "5"), (50, "4"), (55, "3"), (59, "2"), (64, "1"),
        ]
        let nearestString = nearest.flatMap { pitch in
            stringNames.min { abs($0.0 - pitch) < abs($1.0 - pitch) }
        }
        return VStack(spacing: 4) {
            Text(nearest.map {
                PitchName.name(pitch: $0, preferFlats: flat)
            } ?? "—")
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .foregroundStyle(
                    cents.map { abs($0) <= 5 } == true
                        ? Theme.playGreen : Theme.text)
            Text(frequency.map {
                String(format: "%.1f Hz", $0)
            } ?? language.t(.tunerHint))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            if let cents {
                Text((cents == 0 || abs(cents) <= 5)
                     ? language.t(.inTune)
                     : "\(cents > 0 ? "+" : "")\(cents) "
                        + language.t(.cents))
                    .font(.caption.bold())
                    .foregroundStyle(abs(cents) <= 5
                                     ? Theme.playGreen : Theme.chord)
                // Cents needle
                GeometryReader { geometry in
                    let width = geometry.size.width.isFinite
                        ? max(0, geometry.size.width) : 0
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Theme.panel)
                            .frame(height: 8)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(abs(cents) <= 5 ? Theme.playGreen : Theme.chord)
                            .frame(width: 6, height: 14)
                            .offset(x: width / 2
                                    + CGFloat(max(-50, min(50, cents)))
                                        / 50 * (width / 2 - 4) - 3)
                    }
                }
                .frame(height: 16)
            }
            if let nearestString {
                Text("\(language.t(.string)) \(nearestString.1)")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct LevelBar: View {
    var level: Double
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Theme.panel)
                RoundedRectangle(cornerRadius: 3)
                    .fill(level > 0.85 ? Color.red : Theme.playGreen)
                    .frame(width: (geometry.size.width.isFinite
                        ? max(0, geometry.size.width) : 0)
                        * CGFloat(level.isFinite
                            ? max(0, min(1, level)) : 0))
            }
        }
        .frame(height: 10)
    }
}

// MARK: - Mixer (Logic-style channel strips)

/// Vertical channel fader: drag (or tap) along the track to set the
/// value. Drawn flat — gray track, light handle, hairline border.
struct VerticalFader: View {
    var value: Double
    var range: ClosedRange<Double>
    var onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height.isFinite
                ? max(0, geometry.size.height) : 0
            let fraction = CGFloat(
                (value - range.lowerBound)
                / max(0.0001, range.upperBound - range.lowerBound))
            let clamped = fraction.isFinite
                ? min(1, max(0, fraction)) : 0
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.background)
                    .frame(width: 6)
                    .overlay(RoundedRectangle(cornerRadius: 2)
                        .stroke(Theme.hairline, lineWidth: 1))
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.secondaryText.opacity(0.55))
                    .frame(width: 6, height: height * clamped)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Theme.text)
                    .frame(width: 26, height: 12)
                    .overlay(RoundedRectangle(cornerRadius: 3)
                        .stroke(Color.black.opacity(0.45), lineWidth: 1))
                    .offset(y: -(height - 12) * clamped)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    let usable = max(1, height - 12)
                    let y = min(usable, max(0, gesture.location.y - 6))
                    let newFraction = 1 - Double(y / usable)
                    onChange(range.lowerBound + newFraction
                             * (range.upperBound - range.lowerBound))
                })
        }
    }
}

/// Rotary pan knob: drag vertically to turn, double-tap to center.
/// Indicator sweeps -135° (hard left) to +135° (hard right).
struct PanKnob: View {
    var value: Double // -1...1
    var onChange: (Double) -> Void
    @State private var dragStartValue: Double? = nil

    var body: some View {
        ZStack {
            Circle()
                .fill(Theme.panelAlt)
                .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
            Rectangle()
                .fill(Theme.text)
                .frame(width: 2, height: 9)
                .offset(y: -7)
                .rotationEffect(.degrees(value * 135))
        }
        .frame(width: 30, height: 30)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { gesture in
                if dragStartValue == nil { dragStartValue = value }
                let start = dragStartValue ?? value
                onChange(min(1, max(-1,
                                    start - Double(gesture.translation.height)
                                        / 90)))
            }
            .onEnded { _ in dragStartValue = nil })
        .onTapGesture(count: 2) { onChange(0) }
    }
}

/// Segmented vertical level meter (green / amber / red at the top).
struct VerticalLevelMeter: View {
    var level: Double
    private let segments = 14

    var body: some View {
        VStack(spacing: 2) {
            ForEach((0..<segments).reversed(), id: \.self) { segment in
                let threshold = Double(segment + 1) / Double(segments)
                RoundedRectangle(cornerRadius: 1)
                    .fill(color(for: threshold)
                          .opacity(level >= threshold ? 1 : 0.16))
                    .frame(width: 7)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    private func color(for threshold: Double) -> Color {
        if threshold > 0.88 { return .red }
        if threshold > 0.72 { return Color(red: 0.85, green: 0.65,
                                           blue: 0.25) }
        return Theme.playGreen
    }
}


/// Compact AU plugin slot inside a mixer channel strip (Logic-style
/// insert slot): track strips pick an AU instrument as the track's
/// sound source, the master strip adds AU effects to the master
/// chain. Bypass + open-UI controls appear once a plugin is loaded.
struct MixerPluginSlot: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject private var plugins: PluginHost
    @EnvironmentObject private var language: LanguageStore
    /// nil = master output strip.
    var trackIndex: Int?

    init(store: DocumentStore, trackIndex: Int?) {
        _store = ObservedObject(wrappedValue: store)
        _plugins = ObservedObject(wrappedValue: store.plugins)
        self.trackIndex = trackIndex
    }

    private var isMaster: Bool { trackIndex == nil }
    private var trackSlot: PluginSlot? {
        trackIndex.flatMap { plugins.trackSlot(trackIndex: $0) }
    }
    private var masterSlots: [PluginSlot] { plugins.slots(kind: .master) }

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.caption2)
                Text(language.t(.pluginSlot))
                    .font(.caption2.bold())
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.secondaryText)
            if isMaster {
                ForEach(masterSlots) { slot in
                    slotControls(slot: slot, kind: .master)
                }
                addMenu
            } else if let slot = trackSlot {
                slotControls(slot: slot, kind: .track)
            } else {
                addMenu
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .background(Theme.background.opacity(0.55))
        .cornerRadius(Theme.controlRadius)
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .stroke(Theme.hairline, lineWidth: 1))
        .hoverTip(language.t(isMaster ? .tipPluginMasterSlot
                                       : .tipPluginSlot))
        .onAppear { plugins.scanIfNeeded() }
    }

    private var addMenu: some View {
        Menu {
            if isMaster {
                ForEach(grouped(plugins.availableEffects),
                        id: \.manufacturer) { group in
                    Menu(group.manufacturer) {
                        ForEach(group.items) { descriptor in
                            Button(descriptor.name) {
                                plugins.addEffect(descriptor,
                                                  kind: .master)
                            }
                        }
                    }
                }
            } else if let trackIndex {
                ForEach(grouped(plugins.availableInstruments),
                        id: \.manufacturer) { group in
                    Menu(group.manufacturer) {
                        ForEach(group.items) { descriptor in
                            Button(descriptor.name) {
                                plugins.setTrackInstrument(
                                    descriptor, trackIndex: trackIndex)
                                store.scheduleRestartIfPlaying()
                            }
                        }
                    }
                }
            }
        } label: {
            Label(language.t(.pluginAddEffect),
                  systemImage: "plus.circle")
                .font(.caption2)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .disabled(isMaster ? plugins.availableEffects.isEmpty
                           : plugins.availableInstruments.isEmpty)
        .hoverTip(language.t(isMaster ? .tipPluginMasterSlot
                                       : .tipPluginSlot))
    }

    private func grouped(_ items: [PluginDescriptor])
        -> [(manufacturer: String, items: [PluginDescriptor])] {
        Dictionary(grouping: items, by: \.manufacturerName)
            .map { (manufacturer: $0.key, items: $0.value) }
            .sorted { $0.manufacturer < $1.manufacturer }
    }

    private func slotControls(slot: PluginSlot,
                              kind: PluginChainKind) -> some View {
        VStack(spacing: 2) {
            Text(slot.descriptor.name)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(slot.bypassed
                                 ? Theme.secondaryText : Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .hoverTip(slot.descriptor.name + " · "
                          + slot.descriptor.manufacturerName)
            HStack(spacing: 6) {
                Button {
                    plugins.setBypassed(!slot.bypassed, slot: slot,
                                        kind: kind)
                } label: {
                    Image(systemName: slot.bypassed
                          ? "power.circle" : "power.circle.fill")
                        .font(.caption)
                        .foregroundStyle(slot.bypassed
                                         ? Theme.secondaryText
                                         : Theme.playGreen)
                }
                .buttonStyle(.plain)
                .hoverTip(language.t(.pluginBypass))
                Button {
                    plugins.openPluginUI(slot: slot, kind: kind)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(!slot.isLoaded)
                .hoverTip(language.t(.pluginOpenUI))
                Button(role: .destructive) {
                    plugins.removeSlot(slot, kind: kind)
                    if kind == .track {
                        store.scheduleRestartIfPlaying()
                    }
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .hoverTip(language.t(.pluginRemove))
            }
        }
    }
}

struct MixerPanel: View {
    @ObservedObject var store: DocumentStore
    /// Meters follow the coarse (~15 Hz) playback publish; observing
    /// it here keeps meter redraws inside the mixer panel instead of
    /// invalidating the whole window (levels only move while
    /// playing, since DocumentStore.level returns 0 when stopped).
    @ObservedObject private var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _playback = ObservedObject(wrappedValue: store.playback)
    }

    var body: some View {
        ScrollView([.horizontal, .vertical], showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.panelSpacing - 4) {
                ForEach(Array(store.score.tracks.enumerated()),
                        id: \.offset) { index, track in
                    trackStrip(index: index, track: track)
                }
                masterStrip
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(Theme.controlBar)
    }

    private func panLabel(_ pan: Double) -> String {
        if abs(pan) < 0.03 { return "C" }
        return pan < 0 ? "L\(Int((-pan * 100).rounded()))"
                       : "R\(Int((pan * 100).rounded()))"
    }

    private func trackStrip(index: Int, track: Track) -> some View {
        let role = Mixer.role(track: track, tone: store.tone(for: index),
                              allTracks: store.score.tracks,
                              trackIndex: index)
        let selected = index == store.selectedTrackIndex
        return VStack(spacing: 5) {
            Rectangle()
                .fill(Theme.trackColor(index))
                .frame(height: 4)
                .cornerRadius(2)
            Text(track.name.isEmpty ? "\(index + 1)" : track.name)
                .font(.caption.bold())
                .foregroundStyle(selected ? Theme.text
                                          : Theme.secondaryText)
                .lineLimit(1)
            Text(language.t(role.localizationKey))
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            PanKnob(value: store.effectivePan(trackIndex: index)) { pan in
                store.setTrackPan(pan, trackIndex: index)
            }
            .accessibilityLabel(language.t(.pan))
            Text(panLabel(store.effectivePan(trackIndex: index)))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            HStack(alignment: .bottom, spacing: 6) {
                VerticalFader(value: track.volume, range: 0...1.2) { volume in
                    store.setTrackVolume(volume, trackIndex: index)
                }
                .frame(width: 30)
                .accessibilityLabel(language.t(.volume))
                VerticalLevelMeter(level: store.level(trackIndex: index))
                    .accessibilityLabel(language.t(.level))
            }
            .frame(height: 92)
            Text("\(Int((track.volume * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            HStack(spacing: 4) {
                MSButton(label: "M",
                         isOn: store.mutedTracks.contains(index),
                         onColor: Color(red: 0.78, green: 0.25, blue: 0.22),
                         accessibility: language.t(.mute),
                         help: language.t(.tipMute)) {
                    store.toggleMute(trackIndex: index)
                }
                MSButton(label: "S",
                         isOn: store.soloTracks.contains(index),
                         onColor: Color(red: 0.85, green: 0.62, blue: 0.18),
                         accessibility: language.t(.solo),
                         help: language.t(.tipSolo)) {
                    store.toggleSolo(trackIndex: index)
                }
            }
            MixerPluginSlot(store: store, trackIndex: index)
        }
        .frame(width: 96)
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .background(selected ? Theme.panelAlt : Theme.panel)
        .cornerRadius(Theme.panelRadius)
        .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
            .stroke(selected ? Theme.selectionBlue : Theme.hairline,
                    lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { store.selectedTrackIndex = index }
    }

    private var masterStrip: some View {
        VStack(spacing: 5) {
            Rectangle()
                .fill(Theme.secondaryText)
                .frame(height: 4)
                .cornerRadius(2)
            Text(language.t(.master))
                .font(.caption.bold())
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Text(language.t(.accompanimentVolume))
                .font(.caption2)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            Spacer().frame(height: 30)
            Text("C")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            VerticalFader(value: store.accompanimentVolume,
                          range: 0...1.5) { volume in
                store.accompanimentVolume = volume
            }
            .frame(width: 30, height: 92)
            .accessibilityLabel(language.t(.accompanimentVolume))
            Text("\(Int((store.accompanimentVolume * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            MixerPluginSlot(store: store, trackIndex: nil)
        }
        .frame(width: 96)
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .panelCard()
    }
}

// MARK: - Help & settings

struct HelpPanel: View {
    @EnvironmentObject private var language: LanguageStore
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.panelSpacing) {
                PanelSection(title: language.t(.helpTab)) {
                    Text(language.t(.helpText))
                        .font(.callout)
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PanelSection(title: language.t(.settingsTab)) {
                    Text(language.t(.shortcutsText))
                        .font(.callout.monospaced())
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PanelSection(title: language.t(.bundledSamples)) {
                    Text(language.t(.aboutSamples))
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.panelPadding)
        }
    }
}

struct SettingsPanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    var onOpenWebFallback: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.panelSpacing) {
                PanelSection(title: language.t(.settingsTitle)) {
                    Picker(language.t(.language),
                           selection: $language.selection) {
                        Text(language.t(.languageSystem)).tag(AppLanguage.system)
                        Text(language.t(.languageChinese)).tag(AppLanguage.chinese)
                        Text(language.t(.languageEnglish)).tag(AppLanguage.english)
                    }
                    .pickerStyle(.segmented)
                    Text(language.t(.languageNote))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                    HStack {
                        Text(language.t(.appearance))
                            .foregroundStyle(Theme.text)
                        Spacer()
                        Text(language.t(.appearanceDark))
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .font(.callout)
                }
                PanelSection(title: language.t(.webFallback)) {
                    Text(language.t(.webFallbackHint))
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                    Button(language.t(.openWebFallback)) {
                        onOpenWebFallback()
                    }
                }
                PanelSection(title: language.t(.bundledSamples)) {
                    Text(language.t(.aboutSamples))
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.panelPadding)
        }
    }
}

// MARK: - Chord panel (bottom tab)

struct ChordPanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject private var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _playback = ObservedObject(wrappedValue: store.playback)
    }

    private var quarter: Double {
        playback.isPlaying
            ? playback.currentQuarter : store.selectionQuarter
    }

    var body: some View {
        let event = ChordTimeline.current(in: store.chordTimeline,
                                          atQuarter: quarter)
        let flat = PitchName.preferFlats(score: store.score)
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 3) {
                Text(language.t(.currentChord))
                    .font(.caption2)
                    .foregroundStyle(Theme.secondaryText)
                Text(event.map {
                    TabCanvasView.transposeChordName(
                        $0.name, by: store.transpose + store.capoSimulation,
                        preferFlats: flat)
                } ?? "—")
                    .font(.title3.bold())
                    .foregroundStyle(Theme.chord)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                if let event, !event.frets.isEmpty {
                    ChordDiagramView(frets: event.frets,
                                     baseFret: max(1, event.baseFret))
                        .frame(width: 92, height: 80)
                }
            }
            .frame(width: 110)
            Rectangle().fill(Theme.hairline).frame(width: 1)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    Text(language.t(.chordLibrary))
                        .font(.caption.bold())
                        .foregroundStyle(Theme.secondaryText)
                    Toggle(language.t(.showChords), isOn: $store.showChords)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 58))],
                              spacing: 6) {
                        ForEach(ChordLibrary.shapes, id: \.name) { shape in
                            Button(shape.name) {
                                store.previewChordShape(frets: shape.frets)
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.secondaryText)
                            .font(.caption)
                        }
                    }
                }
                Text(language.t(.chordPanelHint))
                    .font(.caption2)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(Theme.panelPadding)
        .background(Theme.controlBar)
    }
}

// MARK: - Scale panel (bottom tab)

struct ScalePanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 14) {
                    PanelSection(title: language.t(.scaleFretboard)) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 46))],
                                  spacing: 6) {
                            Button(language.t(.scaleOff)) {
                                store.scaleRoot = -1
                            }
                            .buttonStyle(.bordered)
                            .tint(store.scaleRoot < 0
                                  ? Theme.selectionBlue
                                  : Theme.secondaryText)
                            ForEach(0..<12, id: \.self) { pitchClass in
                                Button(PitchName.name(
                                    pitchClass: pitchClass,
                                    preferFlats: PitchName.preferFlats(
                                        score: store.score))) {
                                    store.scaleRoot = pitchClass
                                }
                                .buttonStyle(.bordered)
                                .tint(store.scaleRoot == pitchClass
                                      ? Theme.selectionBlue
                                      : Theme.secondaryText)
                            }
                        }
                        .font(.caption)
                        if store.scaleRoot >= 0 {
                            Picker(language.t(.scaleFretboard),
                                   selection: $store.scaleMode) {
                                ForEach(ScaleMode.allCases, id: \.self) { mode in
                                    Text(scaleModeLabel(mode)).tag(mode)
                                }
                            }
                        }
                    }
                    PanelSection(title: language.t(.transpose)) {
                        Stepper("\(language.t(.transpose)) "
                                + "\(store.transpose > 0 ? "+" : "")"
                                + "\(store.transpose)",
                                value: $store.transpose, in: -12...12)
                            .onChange(of: store.transpose) { _ in
                                store.scheduleRestartIfPlaying()
                            }
                        Stepper("\(language.t(.capoSim)) "
                                + (store.capoSimulation == 0
                                   ? language.t(.capoNone)
                                   : "\(store.capoSimulation) "
                                       + language.t(.capoFret)),
                                value: $store.capoSimulation, in: 0...12)
                            .onChange(of: store.capoSimulation) { _ in
                                store.scheduleRestartIfPlaying()
                            }
                    }
                    .frame(width: 260)
                }
                Text(language.t(.scalePanelHint))
                    .font(.caption2)
                    .foregroundStyle(Theme.secondaryText)
            }
            .padding(Theme.panelPadding)
        }
        .background(Theme.controlBar)
    }

    private func scaleModeLabel(_ mode: ScaleMode) -> String {
        switch mode {
        case .major: return language.t(.scaleMajor)
        case .minor: return language.t(.scaleMinor)
        case .pentMaj: return language.t(.scalePentMaj)
        case .pentMin: return language.t(.scalePentMin)
        case .blues: return language.t(.scaleBlues)
        case .dorian: return language.t(.scaleDorian)
        case .mixolydian: return language.t(.scaleMixolydian)
        }
    }
}

// MARK: - Practice panel (bottom tab: tempo/loop/trainer + live)

struct PracticePanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(spacing: 10) {
                    PanelSection(title: language.t(.speedTrainer)) {
                        HStack(spacing: 8) {
                            Text("\(language.t(.speed)) "
                                 + "\(Int((store.speed * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.secondaryText)
                            Slider(value: $store.speed, in: 0.3...1.5) { editing in
                                if !editing {
                                    store.scheduleRestartIfPlaying()
                                }
                            }
                        }
                        Toggle(language.t(.fixedTempo),
                               isOn: $store.fixedTempo)
                        Toggle(language.t(.speedTrainer),
                               isOn: $store.trainerEnabled)
                        if store.trainerEnabled {
                            Stepper("\(language.t(.trainerStep)) "
                                    + "\(Int(store.trainerStep))%",
                                    value: $store.trainerStep,
                                    in: 1...20, step: 1)
                            Stepper("\(language.t(.trainerTarget)) "
                                    + "\(Int(store.trainerTarget))%",
                                    value: $store.trainerTarget,
                                    in: 50...150, step: 5)
                        }
                    }
                    PanelSection(title: language.t(.loopRange)) {
                        Toggle(language.t(.loop), isOn: $store.loopEnabled)
                            .onChange(of: store.loopEnabled) { enabled in
                                if enabled {
                                    store.loopStartMeasure =
                                        store.selection.measureIndex
                                    store.loopEndMeasure = min(
                                        store.score.measureCount - 1,
                                        store.selection.measureIndex + 3)
                                }
                            }
                        if store.loopEnabled {
                            Stepper("\(language.t(.loopFrom)) "
                                    + "\(store.loopStartMeasure + 1)",
                                    value: $store.loopStartMeasure,
                                    in: 0...max(0, store.score.measureCount - 1))
                            Stepper("\(language.t(.loopTo)) "
                                    + "\(store.loopEndMeasure + 1)",
                                    value: $store.loopEndMeasure,
                                    in: 0...max(0, store.score.measureCount - 1))
                        }
                        Toggle(language.t(.repeatExpand),
                               isOn: $store.repeatExpand)
                        Toggle(language.t(.metronome), isOn: $store.metronome)
                            .onChange(of: store.metronome) { _ in
                                store.scheduleRestartIfPlaying()
                            }
                        Toggle(language.t(.countIn), isOn: $store.countIn)
                    }
                    PanelSection(title: language.t(.backingTrack)) {
                        if let name = store.backing.fileName {
                            Text(name)
                                .font(.caption)
                                .lineLimit(1)
                            HStack {
                                Text(language.t(.backingOffset))
                                    .foregroundStyle(Theme.secondaryText)
                                Spacer()
                                Text("\(Int(store.backing.offsetMs)) ms")
                                    .monospacedDigit()
                            }
                            Slider(value: Binding(
                                get: { store.backing.offsetMs },
                                set: { value in
                                    store.backing.offsetMs = value
                                    if store.playback.isPlaying {
                                        store.syncBackingToPlayback()
                                    }
                                }), in: -10000...10000, step: 10)
                            HStack(spacing: 6) {
                                ForEach([-100, -10, 10, 100],
                                        id: \.self) { delta in
                                    Button(delta > 0 ? "+\(delta)"
                                           : "\(delta)") {
                                        store.backing.offsetMs +=
                                            Double(delta)
                                        if store.playback.isPlaying {
                                            store.syncBackingToPlayback()
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            Text(language.t(.backingOffsetHint))
                                .font(.caption2)
                                .foregroundStyle(Theme.secondaryText)
                            HStack {
                                Text(language.t(.backingVolume))
                                    .foregroundStyle(Theme.secondaryText)
                                Slider(value: Binding(
                                    get: { store.backing.volume },
                                    set: { store.backing.volume = $0 }),
                                       in: 0...1)
                            }
                            Toggle(language.t(.backingMute), isOn: Binding(
                                get: { store.backing.muted },
                                set: { store.backing.muted = $0 }))
                            Toggle(language.t(.synthMute),
                                   isOn: $store.synthMuted)
                                .onChange(of: store.synthMuted) { _ in
                                    store.scheduleRestartIfPlaying()
                                }
                            Button(language.t(.removeBacking),
                                   role: .destructive) {
                                store.removeBacking()
                            }
                        } else {
                            Text(language.t(.backingNone))
                                .font(.caption2)
                                .foregroundStyle(Theme.secondaryText)
                        }
                        Button(language.t(.importBacking)) {
                            NotificationCenter.default.post(
                                name: .importBackingRequest, object: nil)
                        }
                        Text(language.t(.youtubeLater))
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    PanelSection(title: language.t(.cursorMode)) {
                        Picker(language.t(.cursorMode),
                               selection: $store.cursorMode) {
                            Text(language.t(.cursorBeatLine))
                                .tag(CursorMode.beatLine)
                            Text(language.t(.cursorMeasureHighlight))
                                .tag(CursorMode.measureHighlight)
                            Text(language.t(.cursorScrollOnly))
                                .tag(CursorMode.scrollOnly)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        Toggle(language.t(.focusMode),
                               isOn: $store.focusMode)
                        Toggle(language.t(.keepAwake),
                               isOn: $store.keepAwake)
                        HStack {
                            Text(language.t(.displayScale))
                                .foregroundStyle(Theme.secondaryText)
                            Spacer()
                            ForEach([0.75, 1.0, 1.25, 1.5, 2.0],
                                    id: \.self) { scale in
                                Button("\(Int(scale * 100))%") {
                                    store.zoom = scale
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(abs(store.zoom - scale) < 0.01
                                      ? Theme.selectionBlue
                                      : Theme.secondaryText)
                            }
                        }
                        Text(language.t(.dragLoopHint))
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Text(language.t(.practicePanelHint))
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryText)
                }
                .font(.caption)
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(Theme.panelPadding)
            }
            .frame(width: 300)
            Rectangle().fill(Theme.hairline).frame(width: 1)
            LivePanel(store: store, live: live)
        }
        .background(Theme.controlBar)
    }
}
