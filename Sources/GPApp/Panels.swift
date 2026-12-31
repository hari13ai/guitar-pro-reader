import SwiftUI
import AppKit

/// 8 pt layout grid shared by the top bars, mixer strips and the
/// inspector (Logic Pro / Guitar Pro 8 style): one control height,
/// group gaps twice the intra-group gap, fixed label/value columns
/// so sliders and strips line up instead of each inventing sizes.
enum LayoutGrid {
    static let gap: CGFloat = 8          // between groups / sections
    static let tightGap: CGFloat = 4     // inside one control group
    static let groupGap: CGFloat = 16    // divider slot between groups
    static let edge: CGFloat = 16        // bar / panel outer padding
    static let control: CGFloat = 32     // unified control height
    static let smallControl: CGFloat = 24
    static let mediumGap: CGFloat = 12   // card / strip padding
    /// Minimum hit area: 44 pt on touch (iOS HIG), no-op on
    /// macOS where the dense 24/32 pt mouse targets stay.
    #if os(iOS)
    static let touchTarget: CGFloat = 44
    #else
    static let touchTarget: CGFloat = 0
    #endif
    static let stripWidth: CGFloat = 104 // mixer channel strip
    static let labelColumn: CGFloat = 72 // inspector slider labels
    static let valueColumn: CGFloat = 48 // inspector slider values
    /// One card grid for every panel (settings / tone / edit):
    /// equal-width columns, one gap, top-leading so rows of cards
    /// share a baseline and (via PanelSection filling its cell)
    /// equal height per row.
    static let cardColumns = [GridItem(.adaptive(minimum: 320),
                                       spacing: gap,
                                       alignment: .topLeading)]
    /// Equal-width chip/button grid (techniques, chords, scale).
    static func chipColumns(minimum: CGFloat) -> [GridItem] {
        [GridItem(.adaptive(minimum: minimum), spacing: tightGap,
                  alignment: .topLeading)]
    }
}

// MARK: - Shared bits

/// Edge-aware tooltip placement (pure, self-checked below):
/// prefer below the anchor, then above, then right, then left —
/// the first direction where the bubble fits fully inside the
/// window bounds (inset by `margin`). The cross axis is clamped
/// so a bubble near a left/right (or top/bottom) edge slides
/// along the edge instead of being cut off. If no direction fits
/// (bubble larger than the free space everywhere), fall back to
/// the roomier of below/above, clamped inside the bounds.
/// Coordinates are window-content points, origin top-left,
/// matching SwiftUI's `.global` coordinate space. The web build
enum TooltipPlacement {
    static let margin: CGFloat = 8
    static let gap: CGFloat = 8

    static func origin(anchor: CGRect, tip: CGSize,
                       bounds: CGSize) -> CGPoint {
        let m = margin, g = gap
        func clampX(_ x: CGFloat) -> CGFloat {
            min(max(x, m), max(m, bounds.width - m - tip.width))
        }
        func clampY(_ y: CGFloat) -> CGFloat {
            min(max(y, m), max(m, bounds.height - m - tip.height))
        }
        // Below / above: centered on the anchor, clamped sideways.
        let centeredX = clampX(anchor.midX - tip.width / 2)
        let belowY = anchor.maxY + g
        if belowY + tip.height <= bounds.height - m {
            return CGPoint(x: centeredX, y: belowY)
        }
        let aboveY = anchor.minY - g - tip.height
        if aboveY >= m {
            return CGPoint(x: centeredX, y: aboveY)
        }
        // Right / left: centered on the anchor, clamped vertically.
        let centeredY = clampY(anchor.midY - tip.height / 2)
        let rightX = anchor.maxX + g
        if rightX + tip.width <= bounds.width - m {
            return CGPoint(x: rightX, y: centeredY)
        }
        let leftX = anchor.minX - g - tip.width
        if leftX >= m {
            return CGPoint(x: leftX, y: centeredY)
        }
        // Nowhere fits fully: roomier vertical side, clamped in.
        let spaceBelow = bounds.height - m - belowY
        let spaceAbove = anchor.minY - g - m
        let y = spaceBelow >= spaceAbove ? belowY : aboveY
        return CGPoint(x: centeredX, y: clampY(y))
    }

    /// Unit-style self-check: four window corners, side flips for
    /// a tall bubble, and full containment in every case. Run in
    /// DEBUG builds from HoverTip; mirrored by
    /// Tools/check_tooltip_edges.py for headless verification.
    static func selfCheck() {
        let bounds = CGSize(width: 1200, height: 800)
        let tip = CGSize(width: 220, height: 60)
        func check(_ anchor: CGRect, _ tip: CGSize,
                   _ expected: CGPoint) {
            let p = origin(anchor: anchor, tip: tip, bounds: bounds)
            assert(p == expected, "tooltip origin \(p) != \(expected)")
            assert(p.x >= margin && p.y >= margin
                   && p.x + tip.width <= bounds.width - margin
                   && p.y + tip.height <= bounds.height - margin,
                   "tooltip escapes window: \(p) size \(tip)")
        }
        // Corners: below at top, flipped above at bottom,
        // clamped in from both side edges.
        check(CGRect(x: 16, y: 16, width: 32, height: 32), tip,
              CGPoint(x: 8, y: 56))
        check(CGRect(x: 1152, y: 16, width: 32, height: 32), tip,
              CGPoint(x: 972, y: 56))
        check(CGRect(x: 16, y: 752, width: 32, height: 32), tip,
              CGPoint(x: 8, y: 684))
        check(CGRect(x: 1152, y: 752, width: 32, height: 32), tip,
              CGPoint(x: 972, y: 684))
        // Center anchor keeps the plain below placement.
        check(CGRect(x: 584, y: 384, width: 32, height: 32), tip,
              CGPoint(x: 490, y: 424))
        // Tall bubble: neither below nor above fits, flip sideways.
        let tall = CGSize(width: 220, height: 500)
        check(CGRect(x: 16, y: 384, width: 32, height: 32), tall,
              CGPoint(x: 56, y: 150))
        check(CGRect(x: 1152, y: 384, width: 32, height: 32), tall,
              CGPoint(x: 924, y: 150))
    }
}

/// Reliable hover tooltip: SwiftUI .help on macOS waits ~2s and is
/// easily missed (user reported no tooltips at all), so icon buttons
/// use this custom bubble after a short hover delay instead.
/// The bubble lives in its own borderless NSPanel at .popUpMenu
/// level (window level, above every panel/tab/sheet in the app) —
/// a SwiftUI overlay only sorts within its parent, so sibling
/// tabs/panels drawn later could cover it. Placement is
/// edge-aware (TooltipPlacement): near a window edge the bubble
/// flips direction / clamps so it always shows in full.
struct HoverTip: ViewModifier {
    var text: String
    @State private var task: Task<Void, Never>?
    @State private var presenter = TooltipPanelPresenter()

    func body(content: Content) -> some View {
        content
            // Track the anchor frame in window (.global)
            // coordinates without invalidating the view: the
            // presenter is a reference type, writes are silent.
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear {
                        presenter.anchorFrame = geo.frame(in: .global)
                    }
                    .onChange(of: geo.frame(in: .global)) {
                        presenter.anchorFrame = $0
                    }
            })
            .onHover { hovering in
                task?.cancel()
                if hovering {
                    let text = text
                    task = Task {
                        try? await Task.sleep(
                            nanoseconds: 350_000_000)
                        if !Task.isCancelled {
                            presenter.show(text: text)
                        }
                    }
                } else {
                    presenter.hide()
                }
            }
            .onChange(of: text) { newText in
                if presenter.isVisible {
                    presenter.show(text: newText)
                }
            }
            .onDisappear {
                task?.cancel()
                presenter.hide()
            }
            .onAppear {
                #if DEBUG
                TooltipPlacement.selfCheck()
                #endif
            }
    }
}

/// The bubble itself; hosted in the tooltip panel with a clear
/// margin around it so the shadow is not clipped by the panel.
struct HoverTipBubble: View {
    var text: String
    var body: some View {
        Text(text)
            .font(Theme.hint)
            .foregroundColor(Theme.text)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 200, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            // Fully opaque near-black fill + bright
            // border + deep shadow: text underneath
            // must never show through the bubble.
            .background(Theme.tooltipBackground)
            .cornerRadius(Theme.panelRadius)
            .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
                .stroke(Theme.tooltipBorder, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.65),
                    radius: 10, x: 0, y: 3)
    }
}

/// Presents one tooltip bubble in a floating NSPanel above all
/// app windows/panels/tabs, positioned by TooltipPlacement.
final class TooltipPanelPresenter {
    /// Anchor frame in SwiftUI .global (window-content) coords.
    var anchorFrame: CGRect = .zero
    private var panel: NSPanel?
    private var observers: [NSObjectProtocol] = []
    /// Clear margin inside the panel for the bubble's shadow.
    private let shadowInset: CGFloat = 14

    var isVisible: Bool { panel != nil }

    func show(text: String) {
        guard !text.isEmpty, anchorFrame != .zero,
              let window = NSApplication.shared.keyWindow
                ?? NSApplication.shared.mainWindow,
              let content = window.contentView else { return }
        hide()
        let hosting = NSHostingView(
            rootView: HoverTipBubble(text: text)
                .padding(shadowInset))
        let panelSize = hosting.fittingSize
        let tipSize = CGSize(
            width: panelSize.width - shadowInset * 2,
            height: panelSize.height - shadowInset * 2)
        let placed = TooltipPlacement.origin(
            anchor: anchorFrame, tip: tipSize,
            bounds: content.bounds.size)
        // .global is top-left origin; screen coords are
        // bottom-left. Convert via the content view's screen rect.
        let contentScreen = window.convertToScreen(content.frame)
        let origin = NSPoint(
            x: contentScreen.minX + placed.x - shadowInset,
            y: contentScreen.maxY - placed.y
                - tipSize.height - shadowInset)
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Highest practical level: above panels, tabs, sheets
        // and popovers; never takes focus or clicks.
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle,
                                    .fullScreenAuxiliary]
        panel.contentView = hosting
        panel.orderFrontRegardless()
        self.panel = panel
        // The panel is in screen coords: if the window moves or
        // resizes (or the app resigns active) the anchor has
        // moved away from it, so dismiss instead of floating
        // detached.
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification,
                     NSWindow.didResizeNotification,
                     NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(
                forName: name, object: nil, queue: .main) {
                [weak self] _ in self?.hide()
            })
        }
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
    }
}

extension View {
    func hoverTip(_ text: String) -> some View {
        // Same text as the VoiceOver hint: hover does not exist
        // on iPad / with VoiceOver, the explanation must not
        // be hover-only.
        modifier(HoverTip(text: text))
            .accessibilityHint(text)
    }

    /// Expands the hit area to the platform touch minimum
    /// (44 pt iOS, unchanged on macOS) without changing the
    /// drawn control on macOS.
    func touchHitArea() -> some View {
        frame(minWidth: LayoutGrid.touchTarget,
              minHeight: LayoutGrid.touchTarget)
            .contentShape(Rectangle())
    }

    /// Filled play-green primary button with black text
    /// (9.5:1); .borderedProminent put white on the green
    /// tint at 2.2:1.
    func prominentAccentButton() -> some View {
        modifier(ProminentAccentButton())
    }
}

private struct ProminentAccentButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            .font(Theme.controlLabel.bold())
            .foregroundColor(Theme.onAccent)
            .padding(.horizontal, LayoutGrid.mediumGap)
            .frame(minHeight: max(LayoutGrid.control,
                                  LayoutGrid.touchTarget))
            .background(Theme.playGreen)
            .cornerRadius(Theme.controlRadius)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

/// Flat inspector-style group: small-caps header, #2c2c2c fill,
/// hairline border, small radius — no saturated card colors.
struct PanelSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: LayoutGrid.gap) {
            Text(title)
                .font(Theme.panelTitle)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .padding(LayoutGrid.mediumGap)
        .panelCard()
    }
}

/// Small square M/S toggle used by the track list and mixer strips.
/// Mute lights red, solo lights amber (the two Logic conventions);
/// everything else in the chrome stays gray/orange/green. Lit
/// state uses black text on the fill (white was 2.4:1 on amber).
struct MSButton: View {
    var label: String
    var isOn: Bool
    var onColor: Color
    var accessibility: String
    var help: String? = nil
    var width: CGFloat = 28
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Theme.metadata.bold())
                .foregroundColor(isOn ? Theme.onAccent : Theme.secondaryText)
                .frame(width: max(width, LayoutGrid.touchTarget),
                       height: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
                .contentShape(Rectangle())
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


/// Right-click / double-click numeric entry (Logic Pro double-clicks
/// a value, Ableton click-types; here both open the same popover).
/// Return commits with range clamping, Esc cancels. Attached to the
/// number label of every adjustable value so typing is always one
/// right-click away; the catcher only covers the label, never the
/// slider/fader drag surface.
struct NumericEntryModifier: ViewModifier {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format: String = "%.2f"
    /// Display scale: percent-style labels edit 0...150 while the
    /// stored value is 0...1.5 (scale 100).
    var scale: Double = 1
    var onCommit: (() -> Void)? = nil
    /// False for steppers/pickers/faders whose own controls must
    /// keep left-clicks: right-click then opens a one-item menu.
    var directRightClick: Bool = true
    @EnvironmentObject private var language: LanguageStore
    @State private var showing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .overlay(directRightClick
                     ? AnyView(RightClickCatcher { open() })
                     : AnyView(Color.clear.allowsHitTesting(false)))
            .contextMenu {
                Button(language.t(.numericEntry)) { open() }
            }
            .onTapGesture(count: 2) { open() }
            .hoverTip(language.t(.numericEntryHint))
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                    Text(language.t(.numericEntry))
                        .font(Theme.sectionHeader)
                        .foregroundColor(Theme.text)
                    TextField("", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .focused($focused)
                        .onSubmit { commit() }
                        .onExitCommand { showing = false }
                    Text(String(format: format,
                                range.lowerBound * scale)
                         + " – "
                         + String(format: format,
                                  range.upperBound * scale))
                        .font(Theme.metadata.monospacedDigit())
                        .foregroundColor(Theme.secondaryText)
                }
                .padding(LayoutGrid.gap)
                .onAppear { focused = true }
            }
    }

    private func open() {
        draft = String(format: format, value * scale)
        showing = true
    }

    private func commit() {
        // Accept "12", "12.5", "12,5", "80%", "-6dB", "L30"/"R30".
        var text = draft.trimmingCharacters(in: .whitespaces)
        var sign = 1.0
        if text.hasPrefix("L") || text.hasPrefix("l") {
            sign = -1; text.removeFirst()
        } else if text.hasPrefix("R") || text.hasPrefix("r") {
            text.removeFirst()
        } else if text == "C" || text == "c" {
            text = "0"
        }
        text = text.replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "dB", with: "")
            .replacingOccurrences(of: "ms", with: "")
            .trimmingCharacters(in: .whitespaces)
        if let parsed = Double(text), parsed.isFinite {
            let clamped = min(range.upperBound,
                              max(range.lowerBound,
                                  sign * parsed / scale))
            value = clamped
            onCommit?()
        }
        showing = false
    }
}

/// Transparent NSView that reports right-mouse-down only; left
/// clicks fall through via hitTest returning nil for them is not
/// possible, so it forwards left events to the next responder.
private struct RightClickCatcher: NSViewRepresentable {
    var action: () -> Void
    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }
    func updateNSView(_ view: CatcherView, context: Context) {
        view.action = action
    }
    final class CatcherView: NSView {
        var action: (() -> Void)?
        override func rightMouseDown(with event: NSEvent) { action?() }
        override func mouseDown(with event: NSEvent) {
            // Forward so double-click / button taps underneath work.
            nextResponder?.mouseDown(with: event)
        }
    }
}

extension View {
    func numericEntry(value: Binding<Double>,
                      range: ClosedRange<Double>,
                      format: String = "%.2f",
                      scale: Double = 1,
                      directRightClick: Bool = true,
                      onCommit: (() -> Void)? = nil) -> some View {
        modifier(NumericEntryModifier(value: value, range: range,
                                      format: format, scale: scale,
                                      onCommit: onCommit,
                                      directRightClick: directRightClick))
    }
    func numericEntryInt(value: Binding<Int>,
                         range: ClosedRange<Int>,
                         directRightClick: Bool = false,
                         onCommit: (() -> Void)? = nil) -> some View {
        numericEntry(
            value: Binding(get: { Double(value.wrappedValue) },
                           set: { value.wrappedValue = Int($0.rounded()) }),
            range: Double(range.lowerBound)...Double(range.upperBound),
            format: "%.0f", directRightClick: directRightClick,
            onCommit: onCommit)
    }
}

struct LabeledSlider: View {
    var label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format: String = "%.2f"
    var onCommit: (() -> Void)? = nil
    /// Local drag mirror: volume bindings are deliberately not
    /// @Published (publishing per tick flickered the whole
    /// app), so this row redraws itself from @State while the
    /// binding write only retargets a gain ramp. External
    /// changes still win once not editing (onChange below).
    @State private var localValue: Double? = nil
    @State private var editing = false

    private var displayValue: Double { localValue ?? value }

    var body: some View {
        HStack(spacing: LayoutGrid.gap) {
            Text(label)
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
                .frame(width: LayoutGrid.labelColumn, alignment: .leading)
                .hoverTip(label)
            Slider(value: Binding(
                get: { displayValue },
                set: { localValue = $0; value = $0 }),
                   in: range) { isEditing in
                editing = isEditing
                if !isEditing { onCommit?() }
            }
            .controlSize(.small)
            .frame(minHeight: LayoutGrid.touchTarget)
            .accessibilityLabel(label)
            .accessibilityValue(String(format: format, displayValue))
            .onChange(of: value) { _ in
                if !editing { localValue = nil }
            }
            Text(String(format: format, displayValue))
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: LayoutGrid.valueColumn, alignment: .trailing)
                .numericEntry(value: Binding(
                    get: { displayValue },
                    set: { localValue = $0; value = $0 }),
                    range: range, format: format,
                    onCommit: onCommit)
        }
        .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
    }
}

/// Bare volume slider with the same local-mirror isolation as
/// LabeledSlider, for rows whose value is a plain snapshot
/// (track list mini fader): drag ticks redraw only this
/// control, commit fires once on release.
struct IsolatedVolumeSlider: View {
    var value: Double
    var range: ClosedRange<Double>
    var onChange: (Double) -> Void
    var onCommit: () -> Void
    @State private var localValue: Double? = nil
    @State private var dragStartValue: Double? = nil

    var body: some View {
        Slider(value: Binding(
            get: { localValue ?? value },
            set: { localValue = $0; onChange($0) }),
               in: range) { editing in
            if editing {
                dragStartValue = localValue ?? value
            } else {
                onCommit()
            }
        }
        .onChange(of: value) { newValue in
            // Adopt external changes (new song, commit landing)
            // but not a stale pre-drag snapshot redraw.
            guard let local = localValue else { return }
            if abs(newValue - local) < 0.001
                || newValue != dragStartValue {
                localValue = nil
                dragStartValue = nil
            }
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
        // Bottom-panel tab (音色/音源): sections side by side on
        // wide windows, stacked when narrow.
        ScrollView {
            LazyVGrid(columns: LayoutGrid.cardColumns,
                      alignment: .leading, spacing: LayoutGrid.gap) {
                PanelSection(title: language.t(.toneTab)) {
                    if let track = store.selectedTrack {
                        Text(track.name)
                            .font(.subheadline.bold())
                            .foregroundColor(Theme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .hoverTip(track.name)
                    }
                    pickerRow(label: language.t(.preset)) {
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
                                Text(language.t(kind.localizationKey))
                                    .tag(kind)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    pickerRow(label: language.t(.pickup)) {
                        Picker(language.t(.pickup), selection: Binding(
                            get: { tone.pickup },
                            set: { pickup in
                                update { $0.pickup = pickup }
                            })) {
                            Text(language.t(.pickupNeck)).tag(Pickup.neck)
                            Text(language.t(.pickupMiddle))
                                .tag(Pickup.middle)
                            Text(language.t(.pickupBridge))
                                .tag(Pickup.bridge)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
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
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
                PanelSection(title: language.t(.soundSource)) {
                    pickerRow(label: language.t(.soundSource)) {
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
                        .labelsHidden()
                    }
                    if store.samples.isBankLoaded {
                        pickerRow(label: language.t(.currentTrackInstrument)) {
                            Picker(language.t(.currentTrackInstrument),
                                   selection: Binding(
                                    get: { currentSetId },
                                    set: { setId in
                                        update {
                                            $0.source = .gpBank(setId: setId)
                                        }
                                    })) {
                                ForEach(store.samples.sortedSets) { set in
                                    Text(set.name.isEmpty ? set.id : set.name)
                                        .tag(set.id)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        Text("\(language.t(.gpLibraryLoaded)): "
                             + "\(store.samples.librarySummary.folder ?? "")"
                             + " · \(store.samples.librarySummary.banks) bank · "
                             + "\(store.samples.librarySummary.sets) set")
                            .font(Theme.metadata)
                            .foregroundColor(Theme.secondaryText)
                    }
                    Button(language.t(.loadGpLibrary)) { onLoadLibrary() }
                    Text(language.t(.gpLibraryHint))
                        .font(Theme.hint)
                        .foregroundColor(Theme.secondaryText)
                    Text(language.t(.bundledSamples))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
                // Single-channel AU instrument / Audio FX for
                // the selected track, same PluginHost as the
                // right inspector (synced both ways).
                PluginPanelSection(store: store, scope: .trackOnly)
            }
            .padding(Theme.panelPadding)
        }
        .font(Theme.controlLabelSmall)
        .toggleStyle(.switch)
        .controlSize(.small)
        .background(Theme.controlBar)
    }

    /// Label column shared with LabeledSlider, picker fills the rest
    /// of the row at the unified small-control height.
    private func pickerRow<Content: View>(
        label: String, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: LayoutGrid.gap) {
            Text(label)
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
                .frame(width: LayoutGrid.labelColumn, alignment: .leading)
                .hoverTip(label)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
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

// MARK: - Audio Unit plugins (right inspector)

/// Plugin host UI in the right inspector: the selected
/// track's own chain first (AU instrument + serial AU
/// effects — every track can carry both, independently),
/// then master/monitor AU effect chains, each slot with
/// bypass / open UI / remove / latency. Switching the
/// selected track (track list, mixer strip, score) switches
/// this chain; mixer strips show each track's plugin status
/// at a glance. Scanning starts when this section first
/// appears; slot state (bypass, preset fullState) persists
/// per song via PluginHost.
struct PluginPanelSection: View {
    /// Full inspector (track + Output + Monitor) or the
    /// tone page's single-channel card (selected track's
    /// AU instrument / Audio FX only, GP sound panel +
    /// Logic channel strip style). Both observe the same
    /// PluginHost, so edits stay in sync either way.
    enum Scope { case full, trackOnly }
    var scope: Scope = .full
    @ObservedObject var store: DocumentStore
    @ObservedObject private var plugins: PluginHost
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore, scope: Scope = .full) {
        self.scope = scope
        _store = ObservedObject(wrappedValue: store)
        _plugins = ObservedObject(wrappedValue: store.plugins)
    }

    var body: some View {
        PanelSection(title: language.t(.pluginsTitle)) {
            Text(language.t(.pluginHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if plugins.hasScanned,
               plugins.availableEffects.isEmpty,
               plugins.availableInstruments.isEmpty {
                HStack(spacing: LayoutGrid.gap) {
                    ProgressView().controlSize(.small)
                    Text(language.t(.pluginScanning))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
            }
            // Section 1 — single track channel: Instrument +
            // Insert FX for the selected track only, following
            // the selection. Clearly separate from the Master
            // Bus section below (whole-premix inserts).
            sectionHeader(
                title: language.t(.pluginTrackChannel),
                trackName: store.selectedTrack?.name.isEmpty
                    == false
                    ? store.selectedTrack!.name
                    : "\(store.selectedTrackIndex + 1)",
                color: Theme.trackColor(
                    store.selectedTrackIndex))
            trackInstrumentView
            trackEffectChainView
            pdcLine
            if scope == .full {
            sectionDivider
            // Section 2 — Master Bus: inserts on the whole
            // premix, not on any single track.
            sectionHeader(
                title: language.t(.pluginMasterBus),
                trackName: nil, color: Theme.secondaryText)
            chainView(kind: .master,
                      title: language.t(.pluginMasterChain))
            sectionDivider
            // Section 3 — Monitor Channel: inserts on the live
            // input, separate from playback tracks and Master.
            sectionHeader(
                title: language.t(.pluginMonitorChannel),
                trackName: nil, color: Theme.secondaryText)
            chainView(kind: .monitor,
                      title: language.t(.pluginMonitorChain))
            }
        }
        .onAppear { plugins.scanIfNeeded() }
    }

    /// Inspector plugin section header: color bar + DAW
    /// section name (+ track name for the track channel), on
    /// a tinted band so 单通道 / Master 总线 / 监听通道 read
    /// as distinct regions at a glance.
    private func sectionHeader(title: String,
                               trackName: String?,
                               color: Color) -> some View {
        HStack(spacing: LayoutGrid.tightGap) {
            RoundedRectangle(cornerRadius: Theme.microRadius)
                .fill(color)
                .frame(width: 4, height: 16)
            Text(trackName.map { title + " · " + $0 } ?? title)
                .font(Theme.sectionHeader)
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, LayoutGrid.gap)
        .padding(.vertical, 5)
        .background(Theme.background.opacity(0.55))
        .cornerRadius(Theme.controlRadius)
        .overlay(RoundedRectangle(
            cornerRadius: Theme.controlRadius)
            .stroke(Theme.hairline, lineWidth: 1))
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 1)
            .padding(.vertical, 2)
    }

    /// Track-channel latency + PDC switch, inside the
    /// single-channel section it describes.
    private var pdcLine: some View {
        let latency = plugins.channelLatency(
            trackIndex: store.selectedTrackIndex)
        let comp = plugins.channelCompensation(
            trackIndex: store.selectedTrackIndex)
        return HStack(spacing: LayoutGrid.gap) {
            Text(language.t(.pluginLatency)
                 + " \(latency.samples)smp · "
                 + String(format: "%.1f", latency.milliseconds)
                 + "ms · " + language.t(.pluginCompensation)
                 + " +\(comp.samples)smp")
                .font(Theme.metadata.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Toggle("PDC", isOn: $plugins.pdcEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
                .accessibilityLabel("PDC")
                .hoverTip(language.t(.tipPluginPDC))
        }
        .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
        .hoverTip(language.t(.tipPluginLatency))
    }

    private func chainView(kind: PluginChainKind,
                           title: String) -> some View {
        effectChainView(title: title,
                        slots: plugins.slots(kind: kind),
                        kind: kind) { descriptor in
            plugins.addEffect(descriptor, kind: kind)
        }
    }

    /// Selected track's serial AU effect chain. Adding here
    /// affects only this track; other tracks keep their own
    /// chains (or stay in the premix with none).
    private var trackEffectChainView: some View {
        let trackIndex = store.selectedTrackIndex
        return effectChainView(
            title: language.t(.pluginTrackEffects),
            slots: plugins.effectSlots(trackIndex: trackIndex),
            kind: .trackEffect) { descriptor in
            plugins.addTrackEffect(descriptor,
                                   trackIndex: trackIndex)
        }
    }

    private func effectChainView(
        title: String, slots: [PluginSlot],
        kind: PluginChainKind,
        add: @escaping (PluginDescriptor) -> Void) -> some View {
        VStack(alignment: .leading, spacing: LayoutGrid.gap) {
            Text(title)
                .font(Theme.panelTitle)
                .foregroundColor(Theme.text)
            if slots.isEmpty {
                Text(language.t(.pluginNone))
                    .font(Theme.metadata)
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
                                add(descriptor)
                            }
                        }
                    }
                }
            } label: {
                Text(language.t(.pluginAddEffect))
                    .font(Theme.controlLabelSmall)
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
        return VStack(alignment: .leading, spacing: LayoutGrid.gap) {
            Text(language.t(.pluginTrackInstrument))
                .font(Theme.sectionHeader)
                .foregroundColor(Theme.text)
            Menu {
                Button(language.t(.pluginInstrumentNone)) {
                    // Graph rebuild snapshot-restores the
                    // transport; no restart-from-here needed.
                    plugins.setTrackInstrument(nil,
                                               trackIndex: trackIndex)
                }
                ForEach(groupedInstruments, id: \.manufacturer) { group in
                    Menu(group.manufacturer) {
                        ForEach(group.instruments) { descriptor in
                            Button(descriptor.name) {
                                plugins.setTrackInstrument(
                                    descriptor, trackIndex: trackIndex)
                            }
                        }
                    }
                }
            } label: {
                Text(current?.descriptor.name
                     ?? language.t(.pluginInstrumentNone))
                    .font(Theme.controlLabelSmall)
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
        VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
            HStack(spacing: LayoutGrid.gap) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.descriptor.name)
                        .font(Theme.controlLabelSmall.weight(.semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text(slot.descriptor.manufacturerName)
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !slot.isLoaded, slot.errorMessage == nil {
                    ProgressView().controlSize(.small)
                    Text(language.t(.pluginLoading))
                        .font(Theme.metadata)
                        .foregroundColor(Theme.secondaryText)
                }
                Toggle(language.t(.pluginBypass), isOn: Binding(
                    get: { slot.bypassed },
                    set: { plugins.setBypassed($0, slot: slot,
                                               kind: kind) }))
                    .font(Theme.metadata)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize()
            }
            if let info = plugins.pluginLatency(for: slot) {
                Text(language.t(.pluginLatency)
                     + " \(info.samples)smp · "
                     + String(format: "%.1f", info.milliseconds)
                     + "ms")
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
                    .hoverTip(language.t(.tipPluginLatency))
            }
            if let error = slot.errorMessage {
                Text(error)
                    .font(Theme.metadata)
                    .foregroundColor(Theme.judgeRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: LayoutGrid.gap) {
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
                    // Removal rewires the graph with snapshot
                    // position restore (PlaybackController).
                    plugins.removeSlot(slot, kind: kind)
                }
            }
            .font(Theme.metadata)
            .buttonStyle(.plain)
            .foregroundColor(Theme.selection)
            genericParameters(slot: slot)
        }
        .padding(LayoutGrid.gap)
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
                VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                    ForEach(Array(parameters.prefix(64)),
                            id: \.address) { parameter in
                        HStack(spacing: LayoutGrid.gap) {
                            Text(parameter.displayName)
                                .font(Theme.metadata)
                                .foregroundColor(Theme.secondaryText)
                                .frame(width: 88, alignment: .leading)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .hoverTip(parameter.displayName)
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
                                .font(Theme.metadata.monospacedDigit())
                                .foregroundColor(Theme.text)
                                .lineLimit(1)
                                .frame(width: LayoutGrid.valueColumn,
                                       alignment: .trailing)
                                .numericEntry(value: Binding(
                                    get: { Double(parameter.value) },
                                    set: { parameter.value = Float($0) }),
                                    range: Double(parameter.minValue)
                                        ... Double(parameter.maxValue))
                        }
                        .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
                    }
                }
                .padding(.top, 4)
            }
            .font(Theme.metadata)
            .foregroundColor(Theme.secondaryText)
        }
    }
}

// MARK: - Edit panel

struct EditPanel: View {
    @ObservedObject var store: DocumentStore
    @StateObject private var notePerf = NotePerformanceStore()
    @EnvironmentObject private var language: LanguageStore
    @State private var titleDraft: String = ""
    @State private var velocityDraft: Double = 95
    @State private var quantizeGrid: NoteDuration = .eighth
    // New-score form state
    @State private var newTitle: String = ""
    @State private var newInstrument: Int = 0
    @State private var newTuning: Int = 0
    @State private var newNumerator: Int = 4
    @State private var newDenominator: Int = 4
    @State private var newTempo: Double = 120
    @State private var newBars: Int = 8

    /// Instrument presets for blank scores: (name, GM program,
    /// [(tuning label, open-string pitches high→low)]).
    private static let instruments:
        [(name: String, program: Int,
          tunings: [(label: String, pitches: [Int])])] = [
        ("Electric Guitar", 29, [
            ("EADGBE", [64, 59, 55, 50, 45, 40]),
            ("Drop D", [64, 59, 55, 50, 45, 38]),
            ("Eb", [63, 58, 54, 49, 44, 39]),
            ("DADGAD", [62, 57, 55, 50, 45, 38]),
            ("Open G", [62, 59, 55, 50, 43, 38])]),
        ("Acoustic Guitar", 25, [
            ("EADGBE", [64, 59, 55, 50, 45, 40]),
            ("Drop D", [64, 59, 55, 50, 45, 38]),
            ("DADGAD", [62, 57, 55, 50, 45, 38])]),
        ("Nylon Guitar", 24, [
            ("EADGBE", [64, 59, 55, 50, 45, 40]),
            ("Drop D", [64, 59, 55, 50, 45, 38])]),
        ("Bass", 33, [
            ("EADG", [43, 38, 33, 28]),
            ("Drop D", [43, 38, 33, 26]),
            ("Eb", [42, 37, 32, 27])]),
        ("Bass 5-string", 33, [
            ("BEADG", [43, 38, 33, 28, 23]),
            ("EADGC", [48, 43, 38, 33, 28])]),
        ("Ukulele", 25, [
            ("GCEA", [69, 64, 60, 67]),
            ("Low G", [69, 64, 60, 55])]),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: LayoutGrid.gap) {
                statusSection
                LazyVGrid(columns: LayoutGrid.cardColumns,
                          alignment: .leading,
                          spacing: LayoutGrid.gap) {
                    newScoreSection
                    noteSection
                    techniqueSection
                    NotePerformanceSection(store: store,
                                           perf: notePerf)
                    measureSection
                    keyboardSection
                    scoreInfoSection
                }
            }
            .padding(LayoutGrid.gap)
        }
        .onAppear {
            velocityDraft = Double(store.selectedNote?.velocity ?? 95)
        }
        .onChange(of: store.selectedNote?.velocity) { value in
            if let value { velocityDraft = Double(value) }
        }
    }

    // MARK: Status bar (selection + undo/redo depth + dirty)

    private var selectionStatusText: String {
        var parts: [String] = []
        parts.append(language.selectionLabel(
            measure: store.selection.measureIndex + 1,
            beat: store.selection.beatIndex + 1))
        parts.append(language.t(.voice) + " \(store.selection.voiceIndex + 1)")
        if let note = store.selectedNote {
            parts.append(language.stringFretLabel(
                string: note.string, fret: note.fret))
            parts.append(language.t(.velocity) + " \(note.velocity)")
        }
        return parts.joined(separator: " · ")
    }

    private var statusSection: some View {
        PanelSection(title: language.t(.editTitle)) {
            HStack(spacing: LayoutGrid.gap) {
                Circle()
                    .fill(store.isDirty ? Theme.dirtyYellow
                          : Theme.secondaryText)
                    .frame(width: 8, height: 8)
                    .hoverTip(language.bilingual(
                        store.isDirty ? .unsavedState : .savedState))
                Text(selectionStatusText)
                    .font(Theme.sectionHeader)
                    .foregroundColor(Theme.selection)
                Spacer()
                Text(language.t(.undoSteps) + " \(store.undoCount)"
                     + " · " + language.t(.redoSteps)
                     + " \(store.redoCount)"
                     + " · " + language.t(store.isDirty
                                           ? .unsavedState
                                           : .savedState))
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
                Button(language.t(.undo) + " ⌘Z") { store.undo() }
                    .disabled(!store.canUndo)
                    .hoverTip(language.bilingual(.undo) + " (⌘Z)")
                Button(language.t(.redo) + " ⇧⌘Z") { store.redo() }
                    .disabled(!store.canRedo)
                    .hoverTip(language.bilingual(.redo) + " (⇧⌘Z)")
            }
        }
    }

    // MARK: New blank score

    private var newScoreSection: some View {
        PanelSection(title: language.t(.newScore)) {
            TextField(language.t(.scoreTitleField), text: $newTitle)
                .textFieldStyle(.roundedBorder)
                .hoverTip(language.bilingual(.scoreTitleField))
            HStack(spacing: LayoutGrid.gap) {
                Picker(language.t(.instrument),
                       selection: $newInstrument) {
                    ForEach(Array(Self.instruments.enumerated()),
                            id: \.offset) { index, instrument in
                        Text(instrument.name).tag(index)
                    }
                }
                .hoverTip(language.bilingual(.instrument))
                .onChange(of: newInstrument) { _ in newTuning = 0 }
                Picker(language.t(.tuningPreset),
                       selection: $newTuning) {
                    ForEach(Array(Self.instruments[newInstrument]
                        .tunings.enumerated()), id: \.offset) {
                        index, tuning in
                        Text(tuning.label).tag(index)
                    }
                }
                .hoverTip(language.bilingual(.tuningPreset))
            }
            HStack(spacing: LayoutGrid.gap) {
                Picker(language.t(.timeSignature),
                       selection: $newNumerator) {
                    ForEach([2, 3, 4, 5, 6, 7, 9, 12], id: \.self) {
                        Text("\($0)").tag($0)
                    }
                }
                Picker("", selection: $newDenominator) {
                    ForEach([2, 4, 8, 16], id: \.self) {
                        Text("\($0)").tag($0)
                    }
                }
                .labelsHidden()
                Stepper("\(language.t(.tempoBpm)) \(Int(newTempo))",
                        value: $newTempo, in: 20...400, step: 1)
                    .numericEntry(value: $newTempo, range: 20...400,
                                  format: "%.0f", directRightClick: false)
                Stepper("\(language.t(.barsCount)) \(newBars)",
                        value: $newBars, in: 1...256)
                    .numericEntryInt(value: $newBars, range: 1...256)
            }
            .hoverTip(language.bilingual(.timeSignature))
            Button(language.t(.createBlank)) {
                let instrument = Self.instruments[newInstrument]
                let tuning = instrument.tunings[
                    min(newTuning, instrument.tunings.count - 1)]
                store.createBlankScore(
                    title: newTitle, trackName: instrument.name,
                    midiProgram: instrument.program,
                    tuning: tuning.pitches,
                    numerator: newNumerator,
                    denominator: newDenominator,
                    tempo: newTempo, bars: newBars)
            }
            .hoverTip(language.bilingual(.createBlank))
            Text(language.t(.stepEntryHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
        }
    }

    // MARK: Note / duration / dots / tuplet / velocity

    private var noteSection: some View {
        PanelSection(title: language.t(.duration)) {
            if let note = store.selectedNote {
                HStack(spacing: LayoutGrid.gap) {
                    Stepper("\(language.t(.fret)): \(note.fret)",
                            value: Binding(
                                get: { note.fret },
                                set: { store.setSelectedNoteFret($0) }),
                            in: 0...36)
                        .numericEntryInt(value: Binding(
                            get: { note.fret },
                            set: { store.setSelectedNoteFret($0) }),
                            range: 0...36)
                    Stepper("\(language.t(.string)): \(note.string)",
                            value: Binding(
                                get: { note.string },
                                set: { store.setSelectedNoteString($0) }),
                            in: 1...(store.selectedTrack?.stringCount
                                     ?? 6))
                        .numericEntryInt(value: Binding(
                            get: { note.string },
                            set: { store.setSelectedNoteString($0) }),
                            range: 1...(store.selectedTrack?.stringCount
                                        ?? 6))
                }
            } else {
                Text(language.t(.selectNoteHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
            }
            if let beat = store.selectedBeat {
                // Duration segmented row (GP-style), 8pt grid.
                HStack(spacing: LayoutGrid.tightGap) {
                    ForEach(NoteDuration.allCases, id: \.self) {
                        duration in
                        toggleButton(
                            label: durationShortLabel(duration),
                            active: beat.duration == duration,
                            tip: language.bilingual(.duration)
                                + " · " + durationLabel(duration)
                        ) { store.setSelectedBeatDuration(duration) }
                    }
                }
                HStack(spacing: LayoutGrid.gap) {
                    HStack(spacing: LayoutGrid.tightGap) {
                        ForEach(0...2, id: \.self) { dots in
                            toggleButton(
                                label: dots == 0 ? "·0"
                                    : String(repeating: "·",
                                             count: dots),
                                active: beat.dots == dots,
                                tip: language.bilingual(.dots)
                                    + " \(dots) (;)"
                            ) { store.setSelectedBeatDots(dots) }
                        }
                    }
                    Picker(language.t(.tuplet), selection: Binding(
                        get: { beat.tupletNotes },
                        set: { notes in
                            let inTimeOf: Int
                            switch notes {
                            case 3: inTimeOf = 2
                            case 5, 6, 7: inTimeOf = 4
                            case 9: inTimeOf = 8
                            default: inTimeOf = 0
                            }
                            store.setSelectedBeatTuplet(
                                notes: notes, inTimeOf: inTimeOf)
                        })) {
                        Text(language.t(.tupletNone)).tag(0)
                        Text("3:2").tag(3)
                        Text("5:4").tag(5)
                        Text("6:4").tag(6)
                        Text("7:4").tag(7)
                        Text("9:8").tag(9)
                    }
                    .hoverTip(language.bilingual(.tuplet) + " (')")
                    Toggle(language.t(.rest), isOn: Binding(
                        get: { beat.isRest },
                        set: { _ in store.toggleSelectedBeatRest() }))
                        .hoverTip(language.bilingual(.rest) + " (R)")
                }
            }
            LabeledSlider(
                label: language.t(.velocity),
                value: $velocityDraft, range: 1...127, format: "%.0f",
                onCommit: {
                    store.setSelectedNoteVelocity(Int(velocityDraft))
                })
                .hoverTip(language.bilingual(.velocity) + " 1–127")
                .disabled(store.selectedNote == nil)
            HStack(spacing: LayoutGrid.gap) {
                Button(language.t(.addNote) + " N") {
                    store.addNote(string: store.selection.string,
                                  fret: 0)
                }
                .hoverTip(language.bilingual(.addNote) + " (N)")
                Button(language.t(.deleteNote), role: .destructive) {
                    store.deleteSelectedNote()
                }
                .disabled(store.selectedNote == nil)
                .hoverTip(language.bilingual(.deleteNote)
                          + " (Delete)")
                Button("−♯") { store.transposeSelectedNote(by: -1) }
                    .disabled(store.selectedNote == nil)
                    .hoverTip(language.bilingual(.transpose) + " −1")
                Button("+♯") { store.transposeSelectedNote(by: 1) }
                    .disabled(store.selectedNote == nil)
                    .hoverTip(language.bilingual(.transpose) + " +1")
            }
        }
    }

    // MARK: Techniques (grouped, clear selected state)

    private var techniqueSection: some View {
        PanelSection(title: language.t(.techniques)) {
            techniqueGroup(titleKey: .techGroupFretting, items: [
                (.bend, .techBend, "B"), (.slide, .techSlide, "S"),
                (.hammerOn, .techHammerOn, "H"),
                (.pullOff, .techPullOff, "H"),
                (.vibrato, .techVibrato, "V"),
                (.harmonic, .techHarmonic, "G"),
            ])
            techniqueGroup(titleKey: .techGroupMute, items: [
                (.palmMute, .techPalmMute, "P"),
                (.deadNote, .techDead, "X"),
                (.letRing, .techLetRing, "L"),
                (.ghostNote, .techGhost, ""),
            ])
            techniqueGroup(titleKey: .techGroupExpression, items: [
                (.tie, .techTie, "T"),
                (.accentuated, .techAccent, ""),
                (.staccato, .techStaccato, ""),
            ])
            if let note = store.selectedNote {
                LabeledSlider(
                    label: language.t(.bendAmount),
                    value: Binding(
                        get: { note.bendSemitones },
                        set: { store.setBendSemitones($0) }),
                    range: 0...4, format: "%.1f")
                    .hoverTip(language.bilingual(.bendAmount))
            }
        }
    }

    private func techniqueGroup(
        titleKey: LKey,
        items: [(Technique, LKey, String)]) -> some View {
        VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
            Text(language.t(titleKey))
                .font(Theme.metadata.bold())
                .foregroundColor(Theme.secondaryText)
            LazyVGrid(columns: LayoutGrid.chipColumns(minimum: 88),
                      spacing: LayoutGrid.tightGap) {
                ForEach(items, id: \.1) { technique, key, shortcut in
                    let active = store.selectedNote?
                        .techniques.contains(technique) ?? false
                    toggleButton(
                        label: language.t(key)
                            + (shortcut.isEmpty ? "" : " \(shortcut)"),
                        active: active,
                        tip: language.bilingual(key)
                            + (shortcut.isEmpty ? ""
                               : " (\(shortcut))")
                    ) { store.toggleTechnique(technique) }
                    .disabled(store.selectedNote == nil)
                }
            }
        }
    }

    /// Segmented toggle with an unmistakable selected state:
    /// filled orange + black bold text vs. flat gray.
    private func toggleButton(label: String, active: Bool,
                              tip: String,
                              action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            Text(label)
                .font(Theme.controlLabelSmall.bold())
                .foregroundColor(active ? Theme.onAccent : Theme.text)
                .frame(maxWidth: .infinity,
                       minHeight: max(LayoutGrid.smallControl,
                                      LayoutGrid.touchTarget))
                .contentShape(Rectangle())
                .background(active ? Theme.accentOrange
                            : Theme.panelAlt)
                .cornerRadius(Theme.controlRadius)
                .overlay(RoundedRectangle(
                    cornerRadius: Theme.controlRadius)
                    .stroke(active ? Theme.accentOrange
                            : Theme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .hoverTip(tip)
    }

    // MARK: Measures / selection / quantize

    private var measureSection: some View {
        PanelSection(title: language.t(.measureOps)) {
            HStack(spacing: LayoutGrid.gap) {
                Button(language.t(.insertBeat)) {
                    store.insertBeatAfterSelection()
                }
                .hoverTip(language.bilingual(.insertBeat))
                Button(language.t(.deleteBeat)) {
                    store.deleteSelectedBeat()
                }
                .hoverTip(language.bilingual(.deleteBeat))
            }
            HStack(spacing: LayoutGrid.gap) {
                Button(language.t(.insertMeasure)) {
                    store.addMeasureAfterSelection()
                }
                .hoverTip(language.bilingual(.insertMeasure))
                Button(language.t(.duplicateMeasure) + " D") {
                    store.duplicateSelectedMeasure()
                }
                .hoverTip(language.bilingual(.duplicateMeasure)
                          + " (D)")
                Button(language.t(.deleteMeasure),
                       role: .destructive) {
                    store.deleteSelectedMeasure()
                }
                .hoverTip(language.bilingual(.deleteMeasure))
            }
            HStack(spacing: LayoutGrid.gap) {
                Button(language.t(.copySelection)) {
                    store.copySelection()
                }
                .hoverTip(language.bilingual(.copySelection)
                          + " (⌘C)")
                Button(language.t(.cutSelection)) {
                    store.cutSelection()
                }
                .hoverTip(language.bilingual(.cutSelection)
                          + " (⌘X)")
                Button(language.t(.pasteSelection)) {
                    store.pasteSelection()
                }
                .disabled(!store.hasClipboard)
                .hoverTip(language.bilingual(.pasteSelection)
                          + " (⌘V)")
            }
            HStack(spacing: LayoutGrid.gap) {
                Picker(language.t(.quantizeGrid),
                       selection: $quantizeGrid) {
                    ForEach([NoteDuration.quarter, .eighth,
                             .sixteenth, .thirtySecond],
                            id: \.self) { duration in
                        Text(durationLabel(duration)).tag(duration)
                    }
                }
                .hoverTip(language.bilingual(.quantizeGrid))
                Button(language.t(.quantize) + " Q") {
                    store.quantizeSelection(grid: quantizeGrid)
                }
                .hoverTip(language.bilingual(.quantize) + " (Q)")
            }
            if store.measureIssues.isEmpty {
                Text(language.t(.measureIssuesNone))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
            } else {
                Text(language.t(.measureIssues) + ": "
                     + "\(store.measureIssues.count)")
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.judgeRed)
                ForEach(Array(store.measureIssues.prefix(6)
                    .enumerated()), id: \.offset) { _, issue in
                    Text("\(language.t(.measures)) "
                         + "\(issue.measureIndex + 1) · "
                         + language.t(issue.isTooLong
                                      ? .measureTooLong
                                      : .measureTooShort)
                         + " (\(String(format: "%.2f", issue.actualQuarters))"
                         + " / \(String(format: "%.2f", issue.expectedQuarters)))")
                        .font(Theme.metadata.monospacedDigit())
                        .foregroundColor(Theme.secondaryText)
                }
                Button(language.t(.jumpToIssue)) {
                    store.jumpToFirstIssue()
                }
            }
        }
    }

    // MARK: Keyboard / score info

    private var keyboardSection: some View {
        PanelSection(title: language.t(.editKeyboard)) {
            Text(language.t(.editKeyboardHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
            Toggle(language.t(.writeFromFretboard),
                   isOn: $store.writeFromFretboard)
                .hoverTip(language.bilingual(.writeFromFretboard))
            Text(language.t(.writeFromFretboardHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
        }
    }

    private var scoreInfoSection: some View {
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
                .numericEntry(value: Binding(
                    get: { store.score.tempo },
                    set: { store.setTempo($0) }),
                    range: 30...300, format: "%.0f",
                    directRightClick: false)
        }
    }

    private func durationShortLabel(_ duration: NoteDuration)
        -> String {
        switch duration {
        case .whole: return "1"
        case .half: return "2"
        case .quarter: return "4"
        case .eighth: return "8"
        case .sixteenth: return "16"
        case .thirtySecond: return "32"
        case .sixtyFourth: return "64"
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


/// Input/output device + channel pickers, shared by the
/// Instrument tab and the Settings audio section so the sound
/// source / interface options live in one place (bottom panel).
struct AudioDevicePickers: View {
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
        Picker(language.t(.inputDevice),
               selection: $live.selectedInputID) {
            ForEach(live.inputDevices) { device in
                Text("\(device.name) (\(device.inputChannels)ch)")
                    .tag(device.id)
            }
        }
        .hoverTip(language.t(.tipInputDevice))
        .onChange(of: live.selectedInputID) { _ in
            live.refreshDeviceAudioInfo()
            live.restartIfMonitoring()
        }
        if live.inputDevices.isEmpty {
            Text(language.t(.noInputDevice))
                .font(Theme.controlLabelSmall)
                .foregroundColor(Theme.secondaryText)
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
        .hoverTip(language.t(.tipInputChannel))
        .onChange(of: live.inputChannel) { _ in
            live.restartIfMonitoring()
        }
        // Custom binding: routing changes only when the user picks
        // a device. refreshDevices() on tab appear assigns
        // selectedOutputID directly and must not reroute playback
        // (that silenced all sound when the first listed device
        // was not the one the user was listening to).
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
                    live.refreshDeviceAudioInfo()
                    live.restartIfMonitoring()
                })) {
            ForEach(live.outputDevices) { device in
                Text(device.name).tag(device.id)
            }
        }
        .hoverTip(language.t(.tipOutputDevice))
        Text(language.t(outputHintKey))
            .font(Theme.metadata)
            .foregroundColor(Theme.secondaryText)
    }
}

/// External-interface low-latency settings (Logic / Guitar Pro
/// style): buffer size, sample rate, low-latency mode and CPU
/// overload protection, with the actual device values read back.
/// Used by both the Instrument tab and Settings > Audio.
struct AudioSettingsControls: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore
    var includeDevices: Bool = false
    var includeMonitorButton: Bool = false

    var body: some View {
        if includeDevices {
            AudioDevicePickers(store: store, live: live)
        }
        if includeMonitorButton {
            HStack {
                Button(live.isMonitoring
                       ? language.t(.stopMonitor)
                       : language.t(.startMonitor)) {
                    live.toggleMonitoring()
                }
                .prominentAccentButton()
                .disabled(live.isStarting)
                Button(language.t(.authorizeDevices)) {
                    live.refreshDevices()
                    store.toastMessage = language.t(.deviceListUpdated)
                }
            }
            if live.permissionDenied {
                Text(language.t(.micDenied))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.judgeRed)
            }
        }
        Picker(language.t(.bufferSize),
               selection: Binding(
                get: { live.bufferSize },
                set: { live.userSetBufferSize($0) })) {
            ForEach(AudioBufferSize.allCases, id: \.self) { size in
                Text(size == .frames256
                     ? "\(size.rawValue) \(language.t(.samplesUnit))"
                        + " (\(language.t(.bufferBalanced)))"
                     : "\(size.rawValue) \(language.t(.samplesUnit))")
                    .tag(size)
            }
        }
        .pickerStyle(.menu)
        .hoverTip(language.t(.tipBufferSize))
        .numericEntry(value: Binding(
            get: { Double(live.bufferSize.rawValue) },
            set: { typed in
                let nearest = AudioBufferSize.allCases.min {
                    abs(Double($0.rawValue) - typed)
                        < abs(Double($1.rawValue) - typed)
                }
                if let nearest { live.userSetBufferSize(nearest) }
            }), range: 64...1024, format: "%.0f",
            directRightClick: false)
        Picker(language.t(.sampleRate),
               selection: Binding(
                get: { live.sampleRatePreference },
                set: { live.userSetSampleRatePreference($0) })) {
            Text(language.t(.sampleRateFollow))
                .tag(AudioSampleRatePreference.followDevice)
            ForEach([AudioSampleRatePreference.hz44100, .hz48000,
                     .hz96000], id: \.self) { rate in
                Text(rateLabel(rate.rawValue))
                    .tag(rate)
                    .disabled(isRateUnsupported(rate))
            }
        }
        .pickerStyle(.menu)
        .hoverTip(language.t(.tipSampleRate))
        if !live.supportedSampleRates.isEmpty,
           live.supportedSampleRates.count < 3 {
            Text(language.t(.sampleRateDeviceHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
        }
        Toggle(language.t(.lowLatencyMode),
               isOn: Binding(
                get: { live.lowLatencyMode },
                set: { live.setLowLatencyMode($0) }))
            .hoverTip(language.t(.tipLowLatencyMode))
        Toggle(language.t(.overloadProtection),
               isOn: $live.overloadProtectionEnabled)
            .hoverTip(language.t(.tipOverloadProtection))
        actualValues
        if live.isMonitoring {
            HStack(spacing: LayoutGrid.gap) {
                Text(language.t(.renderLoad))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.secondaryText)
                LevelBar(target: { _ in min(1, live.renderLoad) },
                         smoothed: false)
                Text("\(Int((live.renderLoad * 100).rounded()))%")
                    .font(Theme.controlLabelSmall.monospacedDigit())
                    .foregroundColor(live.renderLoad > 0.85
                                     ? Theme.judgeRed : Theme.text)
            }
            .hoverTip(language.t(.tipOverloadProtection))
        }
        if let notice = live.overloadNotice {
            HStack(alignment: .top, spacing: LayoutGrid.gap) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(Theme.chord)
                Text(notice.atMaximum
                     ? language.t(.overloadAtMaximum)
                     : language.t(.overloadRaised)
                        + " \(notice.bufferSize.rawValue) "
                        + language.t(.samplesUnit))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(language.t(.close)) {
                    live.dismissOverloadNotice()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        Text(language.t(.latencyHint))
            .font(Theme.hint)
            .foregroundColor(Theme.secondaryText)
    }

    /// Actual device values (requests are best-effort): current
    /// sample rate, actual buffer, estimated one-way latency.
    private var actualValues: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let rate = live.currentSampleRate {
                Text("\(language.t(.currentSampleRate)): "
                     + rateLabel(Int(rate.rounded())))
            }
            if let frames = live.actualInputBufferFrames {
                Text("\(language.t(.actualBuffer)): \(frames) "
                     + language.t(.samplesUnit)
                     + outputBufferSuffix)
            }
            if let ms = live.estimatedBufferLatencyMs {
                Text("\(language.t(.estimatedLatency)): "
                     + String(format: "%.1f ms", ms))
            }
        }
        .font(Theme.controlLabelSmall.monospacedDigit())
        .foregroundColor(Theme.secondaryText)
    }

    private var outputBufferSuffix: String {
        guard let output = live.actualOutputBufferFrames,
              output != live.actualInputBufferFrames else {
            return ""
        }
        return " / \(output) \(language.t(.samplesUnit))"
    }

    private func rateLabel(_ hertz: Int) -> String {
        hertz % 1000 == 0
            ? "\(hertz / 1000) kHz"
            : String(format: "%.1f kHz", Double(hertz) / 1000)
    }

    private func isRateUnsupported(
        _ rate: AudioSampleRatePreference) -> Bool {
        !live.supportedSampleRates.isEmpty
            && !live.supportedSampleRates.contains(rate.rawValue)
            && live.sampleRatePreference != rate
    }
}

// MARK: - Practice / live panel

struct LivePanel: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        ScrollView {
            VStack(spacing: LayoutGrid.gap) {
                PanelSection(title: language.t(.liveTitle)) {
                    AudioDevicePickers(store: store, live: live)
                    HStack {
                        Button(live.isMonitoring
                               ? language.t(.stopMonitor)
                               : language.t(.startMonitor)) {
                            live.toggleMonitoring()
                        }
                        .prominentAccentButton()
                        .disabled(live.isStarting)
                        Button(language.t(.authorizeDevices)) {
                            live.refreshDevices()
                            store.toastMessage = language.t(.deviceListUpdated)
                        }
                    }
                    if live.permissionDenied {
                        Text(language.t(.micDenied))
                            .font(Theme.controlLabelSmall)
                            .foregroundColor(Theme.judgeRed)
                    }
                    Text(language.t(.monitorHint))
                        .font(Theme.hint)
                        .foregroundColor(Theme.secondaryText)
                    HStack(spacing: LayoutGrid.gap) {
                        Text(language.t(.inputLevel))
                            .font(Theme.controlLabelSmall)
                            .foregroundColor(Theme.secondaryText)
                        LevelBar(target: { _ in
                                     min(1, live.rawInputPeak)
                                 },
                                 active: live.isMonitoring)
                        if live.inputClipped {
                            Text("CLIP")
                                .font(Theme.controlLabelSmall.bold())
                                .foregroundColor(Theme.judgeRed)
                        }
                    }
                }
                PanelSection(title: language.t(.audioSettingsTitle)) {
                    AudioSettingsControls(store: store, live: live)
                }
                PanelSection(title: language.t(.monitorPreset)) {
                    Picker(language.t(.monitorPreset),
                           selection: $live.preset) {
                        Text(language.t(.presetBypass))
                            .tag(LiveAudioController.MonitorPreset.bypass)
                        Text(language.t(.presetClean))
                            .tag(LiveAudioController.MonitorPreset.clean)
                        Text(language.t(.presetCrunch))
                            .tag(LiveAudioController.MonitorPreset.crunch)
                        Text(language.t(.presetLead))
                            .tag(LiveAudioController.MonitorPreset.lead)
                        Text(language.t(.presetAcoustic))
                            .tag(LiveAudioController.MonitorPreset.acoustic)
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
            }
            .padding(Theme.panelPadding)
        }
        .onAppear { live.refreshDevices() }
    }

}

/// Popover tuner (transport-row tuning-fork button), styled after
/// professional pedal/strobe tuners (TC Electronic / Peterson):
/// big note name, arc gauge -50...+50 cents with tick scale,
/// needle with color scale (green <=5, amber <=15, orange <=30,
/// red beyond), flat/sharp side indicators, in-tune green glow,
/// nearest-string chips. The reading itself is stabilized
/// upstream (TunerReadingStabilizer: median/EMA, note and
/// in-tune hysteresis, hold-and-fade); the needle adds only a
/// critically damped glide on top, never an underdamped spring
/// re-targeted per frame (that overshoot read as flicker).
struct TunerPopoverView: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var live: LiveAudioController
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Display numerals scale with the interface font size
    /// instead of staying at fixed point sizes.
    @ScaledMetric(relativeTo: .largeTitle) private var noteSize: CGFloat = 68
    @ScaledMetric(relativeTo: .title) private var signSize: CGFloat = 30
    @State private var displayedCents: Double = 0
    /// Polyphonic (basic): chord-pitch detection per string,
    /// below the single-note gauge. See PolyTunerModel.
    @State private var polyMode = false
    @StateObject private var poly = PolyTunerModel()

    /// Stabilized readout, rendered as-is: note name, cents and
    /// frequency all come from the same smoothed pitch, so they
    /// can never disagree or flip independently.
    private var reading: (note: String, cents: Int,
                          frequency: Double, nearest: Int,
                          strength: Double, inTune: Bool)? {
        guard let stabilized = live.tunerReading else { return nil }
        let flat = store.preferFlats
        return (PitchName.name(pitch: stabilized.noteMidi,
                               preferFlats: flat),
                Int(stabilized.cents.rounded()),
                stabilized.frequency, stabilized.noteMidi,
                stabilized.strength, stabilized.isInTune)
    }

    private func color(forCents cents: Double) -> Color {
        switch abs(cents) {
        case ...5: return Theme.playGreen
        case ...15: return Theme.judgeAmber
        case ...30: return Theme.tunerOrange
        default: return Theme.judgeRed
        }
    }

    var body: some View {
        let current = reading
        let inTune = current?.inTune == true
        // Held readings fade instead of blanking; the floor
        // keeps the last note legible until it expires.
        let fade = current.map { max(0.25, $0.strength) } ?? 1
        VStack(spacing: Theme.panelSpacing) {
            HStack {
                Image(systemName: "tuningfork")
                    .foregroundColor(inTune ? Theme.playGreen
                                     : Theme.secondaryText)
                Text(language.t(.tuner))
                    .font(.headline)
                    .foregroundColor(Theme.text)
                Spacer()
                Button("-") { live.a4Reference -= 1 }
                    .buttonStyle(.plain)
                    .accessibilityLabel("A4 -1 Hz")
                Text("A4 = \(Int(live.a4Reference)) Hz")
                    .font(Theme.controlLabelSmall.monospacedDigit())
                    .foregroundColor(Theme.secondaryText)
                Button("+") { live.a4Reference += 1 }
                    .buttonStyle(.plain)
                    .accessibilityLabel("A4 +1 Hz")
            }
            // Flat / note / sharp row (TC-style side indicators)
            HStack(alignment: .center, spacing: LayoutGrid.groupGap) {
                Text("♭")
                    .font(.system(size: signSize, weight: .bold))
                    .foregroundColor(
                        current.map { $0.cents < -7 } == true
                            ? color(forCents: displayedCents)
                            : Theme.disabledText)
                Text(current?.note ?? "—")
                    .font(.system(size: noteSize, weight: .bold,
                                  design: .rounded))
                    .foregroundColor(inTune ? Theme.playGreen
                                     : Theme.text)
                    .shadow(color: inTune
                            ? Theme.playGreen.opacity(0.85) : .clear,
                            radius: inTune ? 18 : 0)
                    .frame(minWidth: 110)
                    .opacity(fade)
                Text("♯")
                    .font(.system(size: signSize, weight: .bold))
                    .foregroundColor(
                        current.map { $0.cents > 7 } == true
                            ? color(forCents: displayedCents)
                            : Theme.disabledText)
            }
            gauge(inTune: inTune, strength: current?.strength ?? 0)
                .frame(height: 118)
            // Cents + frequency readout
            HStack(spacing: 14) {
                Text(current.map {
                    $0.inTune
                        ? language.t(.inTune)
                        : "\($0.cents > 0 ? "+" : "")\($0.cents) "
                            + language.t(.cents)
                } ?? language.t(.tunerHint))
                    .font(.title3.bold().monospacedDigit())
                    .foregroundColor(current == nil
                                     ? Theme.secondaryText
                                     : color(forCents: displayedCents))
                if let current {
                    Text(String(format: "%.1f Hz", current.frequency))
                        .font(.callout.monospacedDigit())
                        .foregroundColor(Theme.secondaryText)
                }
            }
            stringChips(nearest: current?.nearest)
                .opacity(fade)
            Picker(language.t(.tuner), selection: $polyMode) {
                Text(language.t(.tunerMono)).tag(false)
                Text(language.t(.tunerPoly)).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if polyMode {
                polyStringList
            }
            if !live.isMonitoring {
                Button(language.t(.startMonitor)) { live.start() }
                    .prominentAccentButton()
            }
            Text(language.t(.standardTuning))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
        }
        .padding(18)
        .frame(width: 340)
        .background(Theme.controlBar)
        .onAppear { live.refreshDevices() }
        .onChange(of: polyMode) { enabled in
            if enabled {
                poly.attach(live: live)
            } else {
                poly.detach(feedbackEnabled: store.feedback.isEnabled)
            }
        }
        .onDisappear {
            poly.detach(feedbackEnabled: store.feedback.isEnabled)
        }
        .onChange(of: live.tunerReading) { _ in
            // Signal loss does NOT snap the needle to center:
            // the stabilizer holds, then fades, then clears;
            // the needle simply stays where it faded out.
            guard let current = reading else { return }
            withAnimation(reduceMotion ? nil
                          : .spring(response: 0.22,
                                    dampingFraction: 0.95)) {
                displayedCents = max(
                    -50, min(50, Double(current.cents)))
            }
        }
    }

    /// Per-string poly readout, low string first. Targets are
    /// the selected track's open tuning (+capo); a row lights
    /// when chord analysis hears that pitch. Exact cents are
    /// shown only for the strongest (primary) pitch — chord
    /// pitches are integer MIDI, so per-string cents would be
    /// fabricated precision.
    private var polyStringList: some View {
        let track = store.selectedTrack
        let targets: [Int] = {
            if let track, !track.isPercussion,
               !track.tuning.isEmpty {
                return track.tuning.map { $0 + track.capo }
            }
            return [64, 59, 55, 50, 45, 40]
        }()
        let detectedCount = targets.filter {
            poly.confidenceByMidi[$0] != nil
        }.count
        return VStack(alignment: .leading,
                      spacing: LayoutGrid.tightGap) {
            Text(language.t(.polyInTuneCount)
                 + " \(detectedCount)/\(targets.count)")
                .font(Theme.metadata.bold())
                .foregroundColor(Theme.secondaryText)
            ForEach(Array(targets.enumerated().reversed()),
                    id: \.offset) { index, target in
                let confidence = poly.confidenceByMidi[target]
                HStack(spacing: LayoutGrid.gap) {
                    Text("\(index + 1)")
                        .font(Theme.controlLabelSmall
                            .monospacedDigit())
                        .foregroundColor(Theme.secondaryText)
                        .frame(width: 16)
                    Text(PitchName.name(
                        pitch: target,
                        preferFlats: store.preferFlats))
                        .font(Theme.controlLabelSmall.bold())
                        .foregroundColor(confidence != nil
                                         ? Theme.playGreen
                                         : Theme.text)
                        .frame(width: 36, alignment: .leading)
                    // Confidence bar (relative salience 0...1).
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.panelAlt)
                            Capsule()
                                .fill(Theme.playGreen)
                                .frame(width: geometry.size.width
                                       * (confidence ?? 0))
                        }
                    }
                    .frame(height: 6)
                    Text(poly.primaryCentsByMidi[target].map {
                        "\($0 > 0 ? "+" : "")\(Int($0.rounded()))¢"
                    } ?? (confidence != nil
                          ? language.t(.polyDetected)
                          : language.t(.polySilent)))
                        .font(Theme.metadata.monospacedDigit())
                        .foregroundColor(confidence != nil
                                         ? Theme.playGreen
                                         : Theme.secondaryText)
                        .frame(width: 52, alignment: .trailing)
                }
            }
            Text(language.t(.polyTunerHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Arc gauge: ticks every 5 cents, labels every 25, colored
    /// in-tune zone at center, spring-smoothed needle.
    private func gauge(inTune: Bool,
                       strength: Double) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2,
                                 y: size.height - 8)
            let radius = min(size.width / 2 - 26,
                             size.height - 30)
            func point(cents: Double, r: CGFloat) -> CGPoint {
                // -50 cents = -62°, +50 = +62° from vertical
                let angle = (cents / 50 * 62 - 90) * .pi / 180
                return CGPoint(x: center.x + r * cos(angle),
                               y: center.y + r * sin(angle))
            }
            // Scale arc
            var arc = Path()
            arc.addArc(center: center, radius: radius,
                       startAngle: .degrees(-152),
                       endAngle: .degrees(-28), clockwise: false)
            context.stroke(arc,
                           with: .color(Theme.hairline),
                           lineWidth: 2)
            // In-tune zone (+-5 cents)
            var zone = Path()
            zone.addArc(center: center, radius: radius,
                        startAngle: .degrees(-96.2),
                        endAngle: .degrees(-83.8),
                        clockwise: false)
            context.stroke(zone,
                           with: .color(Theme.playGreen
                                        .opacity(inTune ? 1 : 0.45)),
                           lineWidth: 6)
            // Ticks + labels
            for cents in stride(from: -50, through: 50, by: 5) {
                let major = cents % 25 == 0
                let inner = point(cents: Double(cents),
                                  r: radius - (major ? 14 : 8))
                let outer = point(cents: Double(cents), r: radius)
                var tick = Path()
                tick.move(to: inner)
                tick.addLine(to: outer)
                context.stroke(
                    tick,
                    with: .color(cents == 0 ? Theme.playGreen
                                 : Theme.secondaryText
                                     .opacity(major ? 0.9 : 0.45)),
                    lineWidth: major ? 2.5 : 1.2)
                if major {
                    let labelPos = point(cents: Double(cents),
                                         r: radius - 27)
                    context.draw(
                        Text(cents > 0 ? "+\(cents)" : "\(cents)")
                            .font(Theme.metadata.monospacedDigit())
                            .foregroundColor(Theme.secondaryText),
                        at: labelPos)
                }
            }
            // Needle: always drawn (parked/dim with no signal,
            // fading with a held reading) so it never pops in
            // or out of existence between frames.
            let needleColor = strength > 0
                ? color(forCents: displayedCents)
                    .opacity(max(0.25, strength))
                : Theme.secondaryText.opacity(0.4)
            let tip = point(cents: displayedCents,
                            r: radius - 4)
            var needle = Path()
            needle.move(to: center)
            needle.addLine(to: tip)
            context.stroke(needle, with: .color(needleColor),
                           lineWidth: 3.5)
            context.fill(
                Path(ellipseIn: CGRect(
                    x: center.x - 7, y: center.y - 7,
                    width: 14, height: 14)),
                with: .color(needleColor))
        }
    }

    /// Standard-tuning string chips; nearest string lights up.
    private func stringChips(nearest: Int?) -> some View {
        let strings: [(Int, String)] = [
            (40, "6 E"), (45, "5 A"), (50, "4 D"),
            (55, "3 G"), (59, "2 B"), (64, "1 E"),
        ]
        let active = nearest.flatMap { pitch in
            strings.min { abs($0.0 - pitch) < abs($1.0 - pitch) }?.0
        }
        return HStack(spacing: 6) {
            ForEach(strings, id: \.0) { string in
                Text(string.1)
                    .font(Theme.sectionHeader.monospacedDigit())
                    .foregroundColor(string.0 == active
                                     ? Theme.onAccent
                                     : Theme.secondaryText)
                    .padding(.horizontal, LayoutGrid.gap)
                    .padding(.vertical, 4)
                    .background(string.0 == active
                                ? Theme.playGreen : Theme.panel)
                    .cornerRadius(Theme.controlRadius)
            }
        }
    }
}

/// Level-meter ballistics, one spec shared with the web version
/// Attack is instant (the
/// bar jumps straight to a louder target), release falls at
/// 12 dB/s instead of snapping to zero when a note ends or the
/// input goes quiet, and the peak line holds for 1 s before
/// falling at the same release rate. Levels are linear 0...1;
/// the dB/s fall is a per-frame multiplier, so it is frame-rate
/// independent. This is what stops the meters flashing on/off:
/// the raw targets are on/off (note velocity, input RMS), the
/// needle is not.
struct MeterBallistics {
    static let releaseDbPerSecond = 12.0
    static let peakHoldSeconds = 1.0
    /// -60 dB: below this the needle is parked at zero.
    static let floor = 0.001

    private(set) var level = 0.0
    private(set) var peak = 0.0
    private var peakHoldUntil = 0.0
    private var lastTime: Double? = nil

    var isSettled: Bool {
        level <= Self.floor && peak <= Self.floor
    }

    /// Advance to `now` (seconds, any monotonic clock) chasing
    /// `target`. Call once per display frame (60 fps).
    mutating func step(target rawTarget: Double, now: Double) {
        let target = rawTarget.isFinite
            ? min(1, max(0, rawTarget)) : 0
        // Clamp dt so returning from a hidden panel / paused
        // TimelineView decays smoothly instead of teleporting.
        let dt = lastTime.map { min(0.25, max(0, now - $0)) } ?? 0
        lastTime = now
        if target >= level {
            level = target // instant attack
        } else {
            level = max(target, level * Self.fallFactor(dt))
        }
        if target >= peak {
            peak = target
            peakHoldUntil = now + Self.peakHoldSeconds
        } else if now >= peakHoldUntil {
            // Fall only for the part of the frame past the hold.
            let fallDt = min(dt, now - peakHoldUntil)
            peak = max(level, peak * Self.fallFactor(fallDt))
        }
        if level < Self.floor { level = 0 }
        if peak < Self.floor { peak = 0 }
    }

    private static func fallFactor(_ dt: Double) -> Double {
        pow(10, -releaseDbPerSecond * dt / 20)
    }
}

/// Reference box for one meter's ballistics. Deliberately not
/// @State/@Published: the TimelineView tick is the single
/// invalidation source, and stepping the ballistics inside its
/// content closure must not invalidate again. The previous
/// shape (@State ballistics stepped from onChange of the
/// timeline date) evaluated every meter body twice per frame
/// — once by the tick with the pre-step (one frame stale)
/// reading, once by the @State write — 120 body passes/s per
/// meter, ~2,040/s for a 16-track mixer plus master.
private final class MeterBallisticsBox {
    private var ballistics = MeterBallistics()
    private var lastStepDate: Date?

    var isSettled: Bool { ballistics.isSettled }

    /// Advance to `date` and return the reading to draw.
    /// Idempotent per date, so a duplicate content evaluation
    /// for the same frame cannot double-step the release.
    func step(target: Double, date: Date)
        -> (level: Double, peak: Double) {
        if date != lastStepDate {
            lastStepDate = date
            ballistics.step(
                target: target,
                now: date.timeIntervalSinceReferenceDate)
        }
        return (ballistics.level, ballistics.peak)
    }
}

/// 60 fps clock + ballistics shared by both meter shapes.
/// Only this view's content re-evaluates per frame. The clock
/// parks once the needle settles while inactive: parking is
/// the one transition that still writes @State (once per
/// park/unpark, from onChange), because the schedule's
/// `paused` flag is only recomputed when this body runs —
/// without it a stopped mixer's meters would tick at 60 fps
/// forever after settling. `target` is sampled once per
/// frame for the step; the park check samples it only while
/// inactive and settled (short-circuit), never during play.
private struct MeterTimeline<Content: View>: View {
    var target: (Date) -> Double
    var active: Bool
    @ViewBuilder var content: (Double, Double) -> Content
    @State private var box = MeterBallisticsBox()
    @State private var clockParked = true

    var body: some View {
        TimelineView(.animation(
            minimumInterval: 1.0 / 60.0,
            paused: clockParked && !active && box.isSettled
                && target(Date()) <= MeterBallistics.floor
        )) { timeline in
            let reading = box.step(target: target(timeline.date),
                                   date: timeline.date)
            content(reading.level, reading.peak)
                .onChange(of: timeline.date) { _ in
                    let shouldPark = !active && box.isSettled
                        && target(Date())
                            <= MeterBallistics.floor
                    if shouldPark != clockParked {
                        clockParked = shouldPark
                    }
                }
        }
    }
}

/// Horizontal level bar with peak-hold line. Samples `target`
/// from a 60 fps TimelineView and runs it through
/// MeterBallistics, so callers hand it the raw on/off value.
/// `active` keeps the clock running while the source is live
/// (monitoring / playing) so an attack is never missed while
/// parked; once settled and inactive the clock pauses.
/// `smoothed: false` renders the raw value (render-load bar,
/// which is a load gauge, not an audio meter).
struct LevelBar: View {
    var target: (Date) -> Double
    var active: Bool = false
    var smoothed: Bool = true

    var body: some View {
        if smoothed {
            MeterTimeline(target: target, active: active) {
                level, peak in
                bar(level: level, peak: peak)
            }
        } else {
            bar(level: target(Date()), peak: 0)
        }
    }

    private func bar(level: Double, peak: Double) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width.isFinite
                ? max(0, geometry.size.width) : 0
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: Theme.smallRadius)
                    .fill(Theme.panel)
                RoundedRectangle(cornerRadius: Theme.smallRadius)
                    .fill(level > 0.85 ? Theme.muteRed : Theme.playGreen)
                    .frame(width: width * CGFloat(clamped(level)))
                if peak > MeterBallistics.floor {
                    Rectangle()
                        .fill(Theme.peakLine)
                        .frame(width: 2)
                        .offset(x: max(0, width - 2)
                                * CGFloat(clamped(peak)))
                }
            }
        }
        .frame(height: 10)
    }

    private func clamped(_ value: Double) -> Double {
        value.isFinite ? max(0, min(1, value)) : 0
    }
}

// MARK: - Mixer (Logic-style channel strips)

/// Vertical channel fader: drag (or tap) along the track to set the
/// value. Drawn flat — gray track, light handle, hairline border.
struct VerticalFader: View {
    var value: Double
    var range: ClosedRange<Double>
    var onChange: (Double) -> Void
    var onCommit: (() -> Void)? = nil
    /// VoiceOver value/hint (call site localizes); the fader is
    /// a custom-drawn control, so without these it is silent
    /// and unadjustable under VoiceOver.
    var accessibilityValueText: String = ""
    var accessibilityHintText: String = ""
    /// Local drag mirror (see LabeledSlider): fader ticks must
    /// not publish into the store — only this handle redraws.
    @State private var localValue: Double? = nil
    @State private var dragStartValue: Double? = nil

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height.isFinite
                ? max(0, geometry.size.height) : 0
            let fraction = CGFloat(
                ((localValue ?? value) - range.lowerBound)
                / max(0.0001, range.upperBound - range.lowerBound))
            let clamped = fraction.isFinite
                ? min(1, max(0, fraction)) : 0
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: Theme.microRadius)
                    .fill(Theme.background)
                    .frame(width: 6)
                    .overlay(RoundedRectangle(cornerRadius: Theme.microRadius)
                        .stroke(Theme.hairline, lineWidth: 1))
                RoundedRectangle(cornerRadius: Theme.microRadius)
                    .fill(Theme.faderFill)
                    .frame(width: 6, height: height * clamped)
                RoundedRectangle(cornerRadius: Theme.smallRadius)
                    .fill(Theme.text)
                    .frame(width: 28, height: 12)
                    .overlay(RoundedRectangle(cornerRadius: Theme.smallRadius)
                        .stroke(Color.black.opacity(0.45), lineWidth: 1))
                    .offset(y: -(height - 12) * clamped)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    if dragStartValue == nil {
                        dragStartValue = localValue ?? value
                    }
                    let usable = max(1, height - 12)
                    let y = min(usable, max(0, gesture.location.y - 6))
                    let newFraction = 1 - Double(y / usable)
                    let newValue = range.lowerBound + newFraction
                        * (range.upperBound - range.lowerBound)
                    localValue = newValue
                    onChange(newValue)
                }
                .onEnded { _ in
                    dragStartValue = nil
                    onCommit?()
                })
            .onChange(of: value) { newValue in
                // Adopt external changes / commit landing, not a
                // stale pre-drag snapshot redraw.
                guard let local = localValue else { return }
                if abs(newValue - local) < 0.001
                    || dragStartValue == nil {
                    localValue = nil
                }
            }
        }
        .focusable()
        .accessibilityElement()
        .accessibilityValue(accessibilityValueText)
        .accessibilityHint(accessibilityHintText)
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) * 0.05
            let current = localValue ?? value
            let next = direction == .increment
                ? min(range.upperBound, current + step)
                : max(range.lowerBound, current - step)
            localValue = next
            onChange(next)
            onCommit?()
        }
    }
}

/// Rotary pan knob: drag vertically to turn, double-tap to center.
/// Indicator sweeps -135° (hard left) to +135° (hard right).
struct PanKnob: View {
    var value: Double // -1...1
    var onChange: (Double) -> Void
    var onCommit: (() -> Void)? = nil
    var accessibilityValueText: String = ""
    var accessibilityHintText: String = ""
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
        .frame(width: max(LayoutGrid.control, LayoutGrid.touchTarget),
               height: max(LayoutGrid.control, LayoutGrid.touchTarget))
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { gesture in
                if dragStartValue == nil { dragStartValue = value }
                let start = dragStartValue ?? value
                onChange(min(1, max(-1,
                                    start - Double(gesture.translation.height)
                                        / 90)))
            }
            .onEnded { _ in dragStartValue = nil; onCommit?() })
        .onTapGesture(count: 2) { onChange(0); onCommit?() }
        .focusable()
        .accessibilityElement()
        .accessibilityValue(accessibilityValueText)
        .accessibilityHint(accessibilityHintText)
        .accessibilityAdjustableAction { direction in
            let next = direction == .increment
                ? min(1, value + 0.05) : max(-1, value - 0.05)
            onChange(next)
            onCommit?()
        }
    }
}

/// Segmented vertical level meter (green / amber / red at the
/// top) with a white peak-hold line. Self-drives at 60 fps from
/// a TimelineView sampling `target` (the raw note-velocity
/// on/off value at the interpolated playhead) through
/// MeterBallistics: instant attack, 12 dB/s release, 1 s peak
/// hold. Only this 8 pt column redraws per frame; the clock
/// pauses once settled while playback is stopped.
struct VerticalLevelMeter: View {
    var target: (Date) -> Double
    var active: Bool = false
    private let segments = 14

    var body: some View {
        MeterTimeline(target: target, active: active) {
            level, peak in
            meter(level: level, peak: peak)
        }
    }

    private func meter(level: Double, peak: Double) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                VStack(spacing: 2) {
                    ForEach((0..<segments).reversed(),
                            id: \.self) { segment in
                        let threshold = Double(segment + 1)
                            / Double(segments)
                        RoundedRectangle(cornerRadius: Theme.microRadius)
                            .fill(color(for: threshold)
                                  .opacity(level >= threshold
                                           ? 1 : 0.16))
                            .frame(width: 8)
                            .frame(maxHeight: .infinity)
                    }
                }
                if peak > MeterBallistics.floor {
                    Rectangle()
                        .fill(Theme.peakLine)
                        .frame(height: 2)
                        .offset(y: -max(0, geometry.size.height - 2)
                                * CGFloat(min(1, peak)))
                }
            }
        }
    }

    private func color(for threshold: Double) -> Color {
        if threshold > 0.88 { return Theme.muteRed }
        if threshold > 0.72 { return Theme.warningAmber }
        return Theme.playGreen
    }
}


/// One mixer channel strip skeleton, shared by track and
/// master strips so every row lands on the same baseline:
/// color bar (4), two-line track name (28), preset slot (24),
/// plugin status (30: chain names + bypass/latency, read-only
/// — editing lives in the right inspector, which follows the
/// selected strip), pan (32), fader + meter (80), value (16),
/// M/S footer (24), 8 pt gaps, 104 pt wide overall.
private struct ChannelStrip<Preset: View, PluginStatus: View,
                            Pan: View, Fader: View,
                            Footer: View>: View {
    var color: Color
    var name: String
    var selected: Bool
    var emphasized: Bool
    var valueText: String
    var onTap: (() -> Void)? = nil
    @ViewBuilder var preset: Preset
    @ViewBuilder var pluginStatus: PluginStatus
    @ViewBuilder var pan: Pan
    @ViewBuilder var fader: Fader
    @ViewBuilder var footer: Footer

    var body: some View {
        Group {
            if let onTap {
                strip.onTapGesture { onTap() }
            } else {
                strip
            }
        }
    }

    private var strip: some View {
        VStack(spacing: LayoutGrid.gap) {
            Rectangle()
                .fill(color)
                .frame(height: 4)
                .cornerRadius(Theme.microRadius)
            Text(name)
                .font(Theme.sectionHeader)
                .foregroundColor(selected || emphasized
                                 ? Theme.text : Theme.secondaryText)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.tail)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .hoverTip(name)
            preset
                .frame(height: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
            pluginStatus
                .frame(height: 30)
            pan
                .frame(height: max(LayoutGrid.control,
                                   LayoutGrid.touchTarget))
            fader
                .frame(height: 80)
            Text(valueText)
                .font(Theme.metadata.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .frame(height: 16)
            footer
                .frame(height: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
        }
        .padding(LayoutGrid.gap)
        .frame(width: LayoutGrid.stripWidth)
        .background(selected || emphasized ? Theme.panelAlt : Theme.panel)
        .cornerRadius(Theme.panelRadius)
        .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
            .stroke(selected ? Theme.accentOrange : Theme.hairline,
                    lineWidth: 1))
        .contentShape(Rectangle())
    }
}

/// A level meter plus the play state that keeps its clock
/// running. This tiny wrapper is the only playback observer in
/// the mixer: observing playback in MixerPanel itself
/// re-evaluated every channel strip (16 on Shine On: preset
/// menus, plugin status, pan/fader rows) on every 15 Hz
/// coarse publish, although strips only need `isPlaying` to
/// gate the meter clock. The meters self-drive at 60 fps
/// (TimelineView + MeterBallistics), so they attack on the
/// note and fall smoothly between notes instead of flashing
/// with the coarse publish.
private struct PlaybackLevelMeter: View {
    @ObservedObject var playback: PlaybackController
    var target: (Date) -> Double

    var body: some View {
        VerticalLevelMeter(target: target,
                           active: playback.isPlaying)
    }
}

struct MixerPanel: View {
    @ObservedObject var store: DocumentStore
    /// Plugin status rows (names/bypass/latency) refresh when
    /// any track chain changes or latency is repolled.
    @ObservedObject private var plugins: PluginHost
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _plugins = ObservedObject(wrappedValue: store.plugins)
    }

    var body: some View {
        ScrollView([.horizontal, .vertical], showsIndicators: false) {
            HStack(alignment: .top, spacing: LayoutGrid.gap) {
                ForEach(Array(store.score.tracks.enumerated()),
                        id: \.offset) { index, track in
                    trackStrip(index: index, track: track)
                }
                masterStrip
            }
            .padding(.horizontal, LayoutGrid.edge)
            .padding(.vertical, LayoutGrid.gap)
        }
        .background(Theme.controlBar)
    }

    private func panLabel(_ pan: Double) -> String {
        if abs(pan) < 0.03 { return "C" }
        return pan < 0 ? "L\(Int((-pan * 100).rounded()))"
                       : "R\(Int((pan * 100).rounded()))"
    }

    private func trackStrip(index: Int, track: Track) -> some View {
        let tone = store.tone(for: index)
        let role = Mixer.role(track: track, tone: tone,
                              allTracks: store.score.tracks,
                              trackIndex: index)
        return ChannelStrip(
            color: Theme.trackColor(index),
            name: track.name.isEmpty ? "\(index + 1)" : track.name,
            selected: index == store.selectedTrackIndex,
            emphasized: false,
            valueText: volumePercentText(index: index),
            onTap: { store.selectedTrackIndex = index }
        ) {
            presetMenu(index: index, track: track, tone: tone,
                       role: role)
        } pluginStatus: {
            trackPluginStatus(index: index)
        } pan: {
            panRow(value: store.effectivePan(trackIndex: index),
                   interactive: true,
                   onCommit: {
                       store.commitTrackPan(trackIndex: index)
                   }) { pan in
                store.setTrackPan(pan, trackIndex: index)
            }
        } fader: {
            faderRow(value: store.effectiveTrackVolume(
                         trackIndex: index),
                     range: 0...1.2,
                     // No interpolatedQuarter here: level()
                     // reads the render session's peak envelope
                     // at the playhead itself, so the old call
                     // was pure waste per meter per frame (and,
                     // before the latency cache, a synchronous
                     // CoreAudio IPC per meter per frame).
                     levelTarget: { _ in
                         store.level(trackIndex: index)
                     },
                     accessibility: language.t(.volume),
                     onCommit: {
                         store.commitTrackVolume(trackIndex: index)
                     }) { volume in
                store.setTrackVolume(volume, trackIndex: index)
            }
        } footer: {
            HStack(spacing: LayoutGrid.gap) {
                MSButton(label: "M",
                         isOn: store.mutedTracks.contains(index),
                         onColor: Theme.muteRed,
                         accessibility: language.t(.mute),
                         help: language.t(.tipMute),
                         width: 40) {
                    store.toggleMute(trackIndex: index)
                }
                MSButton(label: "S",
                         isOn: store.soloTracks.contains(index),
                         onColor: Theme.soloAmber,
                         accessibility: language.t(.solo),
                         help: language.t(.tipSolo),
                         width: 40) {
                    store.toggleSolo(trackIndex: index)
                }
            }
        }
    }

    private var masterStrip: some View {
        ChannelStrip(
            color: Theme.secondaryText,
            name: language.t(.master),
            selected: false,
            emphasized: true,
            valueText: "\(Int((store.accompanimentVolume * 100).rounded()))%"
        ) {
            // Same preset slot geometry as track strips; the master
            // fader drives the accompaniment volume.
            Text(language.t(.accompanimentVolume))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, LayoutGrid.gap)
                .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
                .background(Theme.background.opacity(0.55))
                .cornerRadius(Theme.controlRadius)
                .overlay(RoundedRectangle(
                    cornerRadius: Theme.controlRadius)
                    .stroke(Theme.hairline, lineWidth: 1))
                .hoverTip(language.t(.accompanimentVolume))
        } pluginStatus: {
            masterPluginStatus
        } pan: {
            panRow(value: 0, interactive: false) { _ in }
        } fader: {
            faderRow(value: store.accompanimentVolume, range: 0...1.5,
                     levelTarget: { _ in
                         // Master meter: true output peak from
                         // the main-mixer tap (post-fader signal,
                         // peak hold in MeterBallistics).
                         store.playback.outputPeakLevel
                     },
                     accessibility: language.t(.accompanimentVolume)) {
                volume in
                store.accompanimentVolume = volume
            }
        } footer: {
            // Reserved M/S row: keeps the master strip the same
            // height as track strips without inventing a master mute.
            Color.clear
        }
    }

    private func volumePercentText(index: Int) -> String {
        let percent = Int((store.effectiveTrackVolume(trackIndex: index) * 100).rounded())
        return "\(percent)%"
    }

    /// Read-only plugin status for one track strip: first
    /// plugin name (+N more), then FX count / bypass count /
    /// channel latency. Tapping the strip selects the track
    /// and the right inspector shows its full chain.
    private func trackPluginStatus(index: Int) -> some View {
        let instrument = plugins.trackSlot(trackIndex: index)
        let effects = plugins.effectSlots(trackIndex: index)
        let all = (instrument.map { [$0] } ?? []) + effects
        let latency = plugins.channelLatency(trackIndex: index)
        return pluginStatusView(
            slots: all,
            detail: effects.isEmpty
                ? nil : "FX\(effects.count)",
            latencyMs: all.isEmpty ? nil : latency.milliseconds)
    }

    private var masterPluginStatus: some View {
        let slots = plugins.slots(kind: .master)
        let latency = plugins.channelLatency(trackIndex: nil)
        return pluginStatusView(
            slots: slots,
            detail: slots.isEmpty
                ? nil : "FX\(slots.count)",
            latencyMs: slots.isEmpty ? nil : latency.milliseconds)
    }

    private func pluginStatusView(slots: [PluginSlot],
                                  detail: String?,
                                  latencyMs: Double?)
        -> some View {
        let bypassed = slots.filter(\.bypassed).count
        let names = slots.map(\.descriptor.name)
            .joined(separator: " + ")
        return VStack(alignment: .leading, spacing: 1) {
            Text(slots.isEmpty
                 ? language.t(.pluginNone)
                 : slots[0].descriptor.name
                    + (slots.count > 1
                       ? " +\(slots.count - 1)" : ""))
                .font(Theme.metadata.weight(.semibold))
                .foregroundColor(slots.isEmpty
                                 ? Theme.secondaryText
                                 : Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Text([detail,
                  // BYP: strip width cannot fit 旁通×n next to
                  // FX count + latency; full names in tooltip.
                  bypassed > 0
                      ? "BYP\(bypassed)" : nil,
                  latencyMs.map { ms in
                      // Compact: strip inner width is ~72 pt.
                      ms >= 10
                          ? String(format: "%.0fms", ms)
                          : String(format: "%.1fms", ms)
                  }]
                .compactMap { $0 }
                .joined(separator: " "))
                .font(Theme.metadata.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LayoutGrid.gap)
        .padding(.vertical, 3)
        .background(Theme.background.opacity(0.55))
        .cornerRadius(Theme.controlRadius)
        .overlay(RoundedRectangle(
            cornerRadius: Theme.controlRadius)
            .stroke(Theme.hairline, lineWidth: 1))
        .hoverTip(slots.isEmpty
                  ? language.t(.pluginsTitle)
                      + ": " + language.t(.pluginNone)
                  : names)
    }

    /// Tone preset selector filling the strip width; applying a
    /// preset keeps the track's sound source, exactly like the
    /// inspector's preset picker. The mix role rides in the tooltip.
    private func presetMenu(index: Int, track: Track,
                            tone: ToneSettings,
                            role: MixRole) -> some View {
        Menu {
            ForEach(track.isPercussion
                    ? [.drums]
                    : ToneKind.allCases.filter { $0 != .drums },
                    id: \.self) { kind in
                Button {
                    var preset = ToneSettings.preset(kind: kind)
                    preset.source = tone.source
                    store.setTone(preset, for: index)
                } label: {
                    if kind == tone.kind {
                        Label(language.t(kind.localizationKey),
                              systemImage: "checkmark")
                    } else {
                        Text(language.t(kind.localizationKey))
                    }
                }
            }
        } label: {
            HStack(spacing: LayoutGrid.tightGap) {
                Text(language.t(tone.kind.localizationKey))
                    .font(Theme.metadata)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
            }
            .foregroundColor(Theme.text)
            .padding(.horizontal, LayoutGrid.gap)
            .frame(maxWidth: .infinity)
            .frame(minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
            .background(Theme.background.opacity(0.55))
            .cornerRadius(Theme.controlRadius)
            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .stroke(Theme.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(language.t(.preset))
        .hoverTip(language.t(.preset) + ": "
                  + language.t(tone.kind.localizationKey) + " · "
                  + language.t(role.localizationKey))
    }

    private func panRow(value: Double, interactive: Bool,
                        onCommit: (() -> Void)? = nil,
                        onChange: @escaping (Double) -> Void)
        -> some View {
        HStack(spacing: LayoutGrid.gap) {
            PanKnob(value: value, onChange: onChange, onCommit: onCommit,
                    accessibilityValueText: panLabel(value),
                    accessibilityHintText: language.t(.adjustValueHint))
                .opacity(interactive ? 1 : 0.35)
                .allowsHitTesting(interactive)
                .accessibilityLabel(language.t(.pan))
            Text(panLabel(value))
                .font(Theme.metadata.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .frame(width: 40, alignment: .leading)
                .numericEntry(value: Binding(
                    get: { value }, set: { onChange($0) }),
                    range: -1...1, format: "%.0f", scale: 100,
                    onCommit: onCommit)
        }
        .frame(maxWidth: .infinity)
    }

    private func faderRow(value: Double,
                          range: ClosedRange<Double>,
                          levelTarget: @escaping (Date) -> Double,
                          accessibility: String,
                          onCommit: (() -> Void)? = nil,
                          onChange: @escaping (Double) -> Void)
        -> some View {
        HStack(alignment: .bottom, spacing: LayoutGrid.gap) {
            VerticalFader(value: value, range: range,
                          onChange: onChange, onCommit: onCommit,
                          accessibilityValueText:
                            "\(Int((value * 100).rounded()))%",
                          accessibilityHintText:
                            language.t(.adjustValueHint))
                .frame(width: max(LayoutGrid.control,
                                  LayoutGrid.touchTarget))
                .accessibilityLabel(accessibility)
                .numericEntry(value: Binding(
                    get: { value }, set: { onChange($0) }),
                    range: range, format: "%.0f", scale: 100,
                    directRightClick: false, onCommit: onCommit)
            PlaybackLevelMeter(playback: store.playback,
                               target: levelTarget)
                .frame(width: LayoutGrid.gap)
                .accessibilityLabel(language.t(.level))
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Settings

/// Settings page, grouped like Logic / Guitar Pro / Yousician:
/// audio, playback, score, practice, appearance, shortcuts,
/// library. Every control has a bilingual hover explanation,
/// persists immediately, and a saved value is never overwritten
/// by a default (see DocumentStore / LiveAudioController init).
struct SettingsPanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore

    private var feedback: FeedbackController { store.feedback }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                Text(language.t(.settingsSavedNote))
                    .font(Theme.metadata)
                    .foregroundColor(Theme.secondaryText)
                LazyVGrid(columns: LayoutGrid.cardColumns,
                          alignment: .leading,
                          spacing: LayoutGrid.gap) {
                    audioSection
                    playbackSection
                    scoreSection
                    practiceSection
                    appearanceSection
                    librarySection
                }
                PanelSection(title: language.t(.settingsShortcuts)) {
                    Text(language.t(.shortcutsText))
                        .font(Theme.controlLabelSmall.monospaced())
                        .foregroundColor(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(language.t(.helpText))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PanelSection(title: language.t(.bundledSamples)) {
                    Text(language.t(.aboutSamples))
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.panelPadding)
        }
        .font(Theme.controlLabelSmall)
        .toggleStyle(.switch)
        .controlSize(.small)
        .onAppear { store.live.refreshDevices() }
    }

    private var audioSection: some View {
        PanelSection(title: language.t(.settingsAudio)) {
            AudioSettingsControls(store: store, live: store.live,
                                  includeDevices: true,
                                  includeMonitorButton: true)
        }
    }

    private var playbackSection: some View {
        PanelSection(title: language.t(.settingsPlayback)) {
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
            .hoverTip(language.t(.tipCursorMode))
            Toggle(language.t(.followPlayback),
                   isOn: $store.followPlayback)
                .hoverTip(language.t(.tipFollowPlayback))
            Toggle(language.t(.horizontalScroll),
                   isOn: $store.horizontalScroll)
                .hoverTip(language.t(.tipHorizontalScroll))
            Toggle(language.t(.countIn), isOn: $store.countIn)
                .hoverTip(language.t(.tipCountIn))
            Toggle(language.t(.metronome), isOn: $store.metronome)
                .hoverTip(language.t(.tipMetronome))
            sliderRow(label: language.t(.speed),
                      value: $store.speed, range: 0.3...1.5,
                      valueText: "\(Int((store.speed * 100).rounded()))%",
                      tip: language.t(.tipSpeedSetting)) {
                store.scheduleRestartIfPlaying()
            }
            Toggle(language.t(.keepAwake), isOn: $store.keepAwake)
                .hoverTip(language.t(.tipKeepAwake))
        }
    }

    private var scoreSection: some View {
        PanelSection(title: language.t(.settingsScore)) {
            Picker(language.t(.measuresPerRow),
                   selection: $store.measuresPerRow) {
                Text(language.t(.measuresPerRowAuto)).tag(0)
                ForEach([2, 3, 4, 6], id: \.self) { count in
                    Text("\(count)").tag(count)
                }
            }
            .pickerStyle(.menu)
            .hoverTip(language.t(.tipMeasuresPerRow))
            sliderRow(label: language.t(.zoom),
                      value: $store.zoom, range: 0.5...2.5,
                      valueText: "\(Int((store.zoom * 100).rounded()))%",
                      tip: language.t(.tipZoomSetting)) {}
            Toggle(language.t(.showTechniques),
                   isOn: $store.showTechniques)
                .hoverTip(language.t(.tipShowTechniques))
            Toggle(language.t(.showChords), isOn: $store.showChords)
                .hoverTip(language.t(.tipShowChords))
            Toggle(language.t(.staff), isOn: $store.showStaff)
                .hoverTip(language.t(.tipShowStaff))
        }
    }

    private var practiceSection: some View {
        PanelSection(title: language.t(.settingsPractice)) {
            Toggle(language.t(.feedbackEnable),
                   isOn: Binding(
                    get: { feedback.isEnabled },
                    set: { feedback.isEnabled = $0 }))
                .hoverTip(language.t(.feedbackHint))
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
            .pickerStyle(.menu)
            .hoverTip(language.t(.tipJudgeTolerance))
            Toggle(language.t(.waitMode),
                   isOn: Binding(
                    get: { feedback.waitMode },
                    set: { feedback.waitMode = $0 }))
                .hoverTip(language.t(.waitModeHint))
            Toggle(language.t(.muteMyTrack),
                   isOn: Binding(
                    get: { feedback.muteMyTrack },
                    set: { feedback.muteMyTrack = $0 }))
                .hoverTip(language.t(.feedbackHint))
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
        }
    }

    private var appearanceSection: some View {
        PanelSection(title: language.t(.settingsAppearance)) {
            HStack {
                Text(language.t(.appearance))
                Spacer()
                Text(language.t(.appearanceDark))
                    .foregroundColor(Theme.secondaryText)
            }
            .hoverTip(language.t(.tipAppearanceDark))
            Picker(language.t(.fontSize),
                   selection: $store.uiFontScale) {
                Text(language.t(.fontSmall)).tag(0.85)
                Text(language.t(.fontStandard)).tag(1.0)
                Text(language.t(.fontLarge)).tag(1.15)
                Text(language.t(.fontExtraLarge)).tag(1.3)
            }
            .pickerStyle(.segmented)
            .hoverTip(language.t(.tipFontSize))
            Picker(language.t(.language),
                   selection: $language.selection) {
                Text(language.t(.languageSystem)).tag(AppLanguage.system)
                Text(language.t(.languageChinese))
                    .tag(AppLanguage.chinese)
                Text(language.t(.languageEnglish))
                    .tag(AppLanguage.english)
            }
            .pickerStyle(.segmented)
            .hoverTip(language.t(.languageNote))
            Text(language.t(.languageNote))
                .font(Theme.metadata)
                .foregroundColor(Theme.secondaryText)
        }
    }

    private var librarySection: some View {
        PanelSection(title: language.t(.settingsLibrary)) {
            Picker(language.t(.librarySort),
                   selection: Binding(
                    get: { store.library.sortOrder },
                    set: { store.library.sortOrder = $0 })) {
                Text(language.t(.title)).tag(LibrarySortOrder.title)
                Text(language.t(.artist)).tag(LibrarySortOrder.artist)
                Text(language.t(.libraryRecent))
                    .tag(LibrarySortOrder.recent)
                Text(language.t(.sortImported))
                    .tag(LibrarySortOrder.imported)
            }
            .pickerStyle(.menu)
            .hoverTip(language.t(.tipLibrarySort))
            Toggle(language.t(.libraryGroupByArtist),
                   isOn: Binding(
                    get: { store.library.groupByArtist },
                    set: { store.library.groupByArtist = $0 }))
                .hoverTip(language.t(.tipLibraryGroup))
            Text("\(language.t(.libraryTotal)) "
                 + "\(store.library.entries.count)")
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundColor(Theme.secondaryText)
        }
    }

    private func sliderRow(label: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           valueText: String,
                           tip: String,
                           onCommit: @escaping () -> Void)
        -> some View {
        HStack(spacing: LayoutGrid.gap) {
            Text(label)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
                .frame(width: LayoutGrid.labelColumn, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { onCommit() }
            }
            Text(valueText)
                .font(Theme.controlLabelSmall.monospacedDigit())
                .frame(width: LayoutGrid.valueColumn, alignment: .trailing)
                .numericEntry(value: value, range: range,
                              onCommit: onCommit)
        }
        .hoverTip(tip)
    }
}

// MARK: - Chord panel (bottom tab)

/// Current-chord column: the only part of the chord panel
/// that follows the playhead, so it is the only playback
/// observer -- the chord library grid beside it no longer
/// re-evaluates on every 15 Hz coarse publish.
private struct CurrentChordColumn: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject private var playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        _playback = ObservedObject(wrappedValue: store.playback)
    }

    var body: some View {
        let quarter = playback.isPlaying
            ? playback.currentQuarter : store.selectionQuarter
        let event = ChordTimeline.current(in: store.chordTimeline,
                                          atQuarter: quarter)
        let flat = store.preferFlats
        VStack(spacing: 3) {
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
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            if let event, !event.frets.isEmpty {
                ChordDiagramView(frets: event.frets,
                                 baseFret: max(1, event.baseFret))
                    .frame(width: 92, height: 80)
            }
        }
        .frame(width: 110)
    }
}

struct ChordPanel: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        HStack(alignment: .top, spacing: LayoutGrid.gap) {
            CurrentChordColumn(store: store)
            Rectangle().fill(Theme.hairline).frame(width: 1)
            VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                HStack(spacing: 14) {
                    Text(language.t(.chordLibrary))
                        .font(Theme.sectionHeader)
                        .foregroundColor(Theme.secondaryText)
                    Toggle(language.t(.showChords), isOn: $store.showChords)
                        .font(Theme.controlLabelSmall)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                ScrollView {
                    LazyVGrid(columns: LayoutGrid.chipColumns(
                                  minimum: 58),
                              spacing: LayoutGrid.tightGap) {
                        ForEach(ChordLibrary.shapes, id: \.name) { shape in
                            Button(shape.name) {
                                store.previewChordShape(frets: shape.frets)
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.secondaryText)
                            .font(Theme.controlLabelSmall)
                            .frame(maxWidth: .infinity,
                                   minHeight: max(LayoutGrid.smallControl,
                                   LayoutGrid.touchTarget))
                        }
                    }
                }
                Text(language.t(.chordPanelHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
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
            VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                VStack(alignment: .leading, spacing: LayoutGrid.gap) {
                    PanelSection(title: language.t(.scaleFretboard)) {
                        LazyVGrid(columns: LayoutGrid.chipColumns(
                                      minimum: 46),
                                  spacing: LayoutGrid.tightGap) {
                            Button(language.t(.scaleOff)) {
                                store.scaleRoot = -1
                            }
                            .buttonStyle(.bordered)
                            .tint(store.scaleRoot < 0
                                  ? Theme.accentOrange
                                  : Theme.secondaryText)
                            ForEach(0..<12, id: \.self) { pitchClass in
                                Button(PitchName.name(
                                    pitchClass: pitchClass,
                                    preferFlats: store.preferFlats)) {
                                    store.scaleRoot = pitchClass
                                }
                                .buttonStyle(.bordered)
                                .tint(store.scaleRoot == pitchClass
                                      ? Theme.accentOrange
                                      : Theme.secondaryText)
                            }
                        }
                        .font(Theme.controlLabelSmall)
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
                            .numericEntryInt(value: $store.transpose,
                                             range: -12...12)
                            .onChange(of: store.transpose) { _ in
                                store.scheduleRestartIfPlaying()
                            }
                        Stepper("\(language.t(.capoSim)) "
                                + (store.capoSimulation == 0
                                   ? language.t(.capoNone)
                                   : "\(store.capoSimulation) "
                                       + language.t(.capoFret)),
                                value: $store.capoSimulation, in: 0...12)
                            .numericEntryInt(value: $store.capoSimulation,
                                             range: 0...12)
                            .onChange(of: store.capoSimulation) { _ in
                                store.scheduleRestartIfPlaying()
                            }
                    }
                }
                Text(language.t(.scalePanelHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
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
                VStack(spacing: LayoutGrid.gap) {
                    PanelSection(title: language.t(.speedTrainer)) {
                        HStack(spacing: LayoutGrid.gap) {
                            Text("\(language.t(.speed)) "
                                 + "\(Int((store.speed * 100).rounded()))%")
                                .font(Theme.controlLabelSmall.monospacedDigit())
                                .foregroundColor(Theme.secondaryText)
                                .numericEntry(value: $store.speed,
                                              range: 0.3...1.5, format: "%.0f",
                                              scale: 100,
                                              onCommit: {
                                    store.scheduleRestartIfPlaying()
                                })
                            // Live speed: restart (debounced in
                            // the store) while dragging, not
                            // only on release, from the exact
                            // current playhead.
                            Slider(value: Binding(
                                get: { store.speed },
                                set: { value in
                                    store.speed = value
                                    store.playback
                                        .syncCoarsePositionForRestart()
                                    store.scheduleRestartIfPlaying()
                                }), in: 0.3...1.5)
                        }
                        HStack(spacing: LayoutGrid.tightGap) {
                            ForEach([0.5, 0.75, 1.0, 1.25],
                                    id: \.self) { preset in
                                Button("\(Int(preset * 100))%") {
                                    store.speed = preset
                                    store.playback
                                        .syncCoarsePositionForRestart()
                                    store.scheduleRestartIfPlaying()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(abs(store.speed - preset) < 0.01
                                      ? Theme.accentOrange
                                      : Theme.secondaryText)
                            }
                        }
                        Text(language.t(.liveSpeedHint))
                            .font(Theme.hint)
                            .foregroundColor(Theme.secondaryText)
                        Toggle(language.t(.fixedTempo),
                               isOn: $store.fixedTempo)
                            .onChange(of: store.fixedTempo) { _ in
                                store.playback
                                    .syncCoarsePositionForRestart()
                                store.scheduleRestartIfPlaying()
                            }
                            .hoverTip(language.bilingual(.fixedTempo)
                                      + " · "
                                      + language.t(.fixedTempoHint))
                        Text(language.t(.fixedTempoHint))
                            .font(Theme.hint)
                            .foregroundColor(Theme.secondaryText)
                        Toggle(language.t(.speedTrainer),
                               isOn: $store.trainerEnabled)
                        if store.trainerEnabled {
                            Stepper("\(language.t(.trainerStep)) "
                                    + "\(Int(store.trainerStep))%",
                                    value: $store.trainerStep,
                                    in: 1...20, step: 1)
                                .numericEntry(value: $store.trainerStep,
                                              range: 1...20, format: "%.0f",
                                              directRightClick: false)
                            Stepper("\(language.t(.trainerTarget)) "
                                    + "\(Int(store.trainerTarget))%",
                                    value: $store.trainerTarget,
                                    in: 50...150, step: 5)
                                .numericEntry(value: $store.trainerTarget,
                                              range: 50...150, format: "%.0f",
                                              directRightClick: false)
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
                                .numericEntryInt(value: Binding(
                                    get: { store.loopStartMeasure + 1 },
                                    set: { store.loopStartMeasure = $0 - 1 }),
                                    range: 1...max(1, store.score.measureCount))
                            Stepper("\(language.t(.loopTo)) "
                                    + "\(store.loopEndMeasure + 1)",
                                    value: $store.loopEndMeasure,
                                    in: 0...max(0, store.score.measureCount - 1))
                                .numericEntryInt(value: Binding(
                                    get: { store.loopEndMeasure + 1 },
                                    set: { store.loopEndMeasure = $0 - 1 }),
                                    range: 1...max(1, store.score.measureCount))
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
                                .font(Theme.controlLabelSmall)
                                .lineLimit(1)
                            HStack {
                                Text(language.t(.backingOffset))
                                    .foregroundColor(Theme.secondaryText)
                                Spacer()
                                Text("\(Int(store.backing.offsetMs)) ms")
                                    .monospacedDigit()
                                    .numericEntry(value: Binding(
                                        get: { store.backing.offsetMs },
                                        set: { store.backing.offsetMs = $0 }),
                                        range: -10000...10000,
                                        format: "%.0f",
                                        onCommit: {
                                        if store.playback.isPlaying {
                                            store.syncBackingToPlayback()
                                        }
                                    })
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
                                .font(Theme.hint)
                                .foregroundColor(Theme.secondaryText)
                            HStack {
                                Text(language.t(.backingVolume)
                                     + " \(Int((store.backing.volume * 100).rounded()))%")
                                    .foregroundColor(Theme.secondaryText)
                                    .numericEntry(value: Binding(
                                        get: { store.backing.volume },
                                        set: { store.backing.volume = $0 }),
                                        range: 0...1, format: "%.0f",
                                        scale: 100)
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
                                .font(Theme.metadata)
                                .foregroundColor(Theme.secondaryText)
                        }
                        Button(language.t(.importBacking)) {
                            NotificationCenter.default.post(
                                name: .importBackingRequest, object: nil)
                        }
                        Text(language.t(.youtubeLater))
                            .font(Theme.metadata)
                            .foregroundColor(Theme.secondaryText)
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
                                .foregroundColor(Theme.secondaryText)
                            Spacer()
                            ForEach([0.75, 1.0, 1.25, 1.5, 2.0],
                                    id: \.self) { scale in
                                Button("\(Int(scale * 100))%") {
                                    store.zoom = scale
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(abs(store.zoom - scale) < 0.01
                                      ? Theme.accentOrange
                                      : Theme.secondaryText)
                            }
                        }
                        Text(language.t(.dragLoopHint))
                            .font(Theme.hint)
                            .foregroundColor(Theme.secondaryText)
                    }
                    Text(language.t(.practicePanelHint))
                        .font(Theme.hint)
                        .foregroundColor(Theme.secondaryText)
                }
                .font(Theme.controlLabelSmall)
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

// MARK: - Top10 #3: command palette (Cmd+K)

/// One runnable command in the palette. ContentView builds the
/// list (it owns the sheet/panel state some commands touch);
/// this file owns search + presentation only.
struct PaletteCommand: Identifiable {
    var id: String
    var title: String
    var subtitle: String = ""
    var icon: String
    var keywords: String = ""
    var action: () -> Void
}

/// Pure search: every whitespace-separated query token must
/// appear in title/subtitle/keywords (case-insensitive);
/// title-prefix matches rank first, original order otherwise.
/// Mirrored by Tools/check_top10_1_5.py.
enum CommandPaletteFilter {
    static func filtered(_ commands: [PaletteCommand],
                         query: String) -> [PaletteCommand] {
        let tokens = query.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return commands }
        let matched = commands.enumerated().filter { _, command in
            let haystack = (command.title + " " + command.subtitle
                            + " " + command.keywords).lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
        return matched.sorted { lhs, rhs in
            let leftPrefix = lhs.element.title.lowercased()
                .hasPrefix(tokens[0])
            let rightPrefix = rhs.element.title.lowercased()
                .hasPrefix(tokens[0])
            if leftPrefix != rightPrefix { return leftPrefix }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}

struct CommandPaletteView: View {
    var commands: [PaletteCommand]
    var onClose: () -> Void
    @EnvironmentObject private var language: LanguageStore
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var searchFocused: Bool

    private var filtered: [PaletteCommand] {
        CommandPaletteFilter.filtered(commands, query: query)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: LayoutGrid.gap) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(Theme.secondaryText)
                TextField(language.t(.commandPaletteHint),
                          text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .foregroundColor(Theme.text)
                    .focused($searchFocused)
                    .onSubmit { runSelected() }
                    .onExitCommand { onClose() }
                Text("⌘K")
                    .font(Theme.metadata.monospaced())
                    .foregroundColor(Theme.secondaryText)
            }
            .padding(LayoutGrid.mediumGap)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if filtered.isEmpty {
                Text(language.t(.commandPaletteEmpty))
                    .font(Theme.controlLabelSmall)
                    .foregroundColor(Theme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(LayoutGrid.mediumGap)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(filtered.enumerated()),
                                    id: \.element.id) { index, command in
                                row(command, selected: index == selection)
                                    .id(command.id)
                            }
                        }
                        .padding(LayoutGrid.gap)
                    }
                    .frame(maxHeight: 360)
                    .onChange(of: selection) { index in
                        if filtered.indices.contains(index) {
                            proxy.scrollTo(filtered[index].id)
                        }
                    }
                }
            }
        }
        .frame(width: 520)
        .background(Theme.controlBar)
        .cornerRadius(Theme.panelRadius)
        .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
            .stroke(Theme.hairline, lineWidth: 1))
        .shadow(radius: 18)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _ in selection = 0 }
        .onMoveCommand { direction in
            switch direction {
            case .down:
                selection = min(max(0, filtered.count - 1),
                                selection + 1)
            case .up:
                selection = max(0, selection - 1)
            default:
                break
            }
        }
        .onExitCommand { onClose() }
    }

    private func row(_ command: PaletteCommand,
                     selected: Bool) -> some View {
        Button {
            command.action()
            onClose()
        } label: {
            HStack(spacing: LayoutGrid.gap) {
                Image(systemName: command.icon)
                    .frame(width: 20)
                    .foregroundColor(selected ? Theme.onAccent
                                     : Theme.secondaryText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(command.title)
                        .font(Theme.controlLabelSmall)
                        .foregroundColor(selected ? Theme.onAccent
                                         : Theme.text)
                        .lineLimit(1)
                    if !command.subtitle.isEmpty {
                        Text(command.subtitle)
                            .font(Theme.metadata)
                            .foregroundColor(selected
                                             ? Theme.onAccent
                                             : Theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, LayoutGrid.gap)
            .padding(.vertical, 6)
            .background(selected ? Theme.accentOrange
                        : Color.clear)
            .cornerRadius(Theme.controlRadius)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command.title)
    }

    private func runSelected() {
        guard filtered.indices.contains(selection) else { return }
        filtered[selection].action()
        onClose()
    }
}

// MARK: - Top10 #4: polyphonic tuner (basic)

/// Hold-and-decay state for chord (multi-pitch) detections:
/// a string stays "detected" for `holdSeconds` after its last
/// chord-pitch hit, so a strum does not flicker per hop.
/// Mirrored by Tools/check_top10_1_5.py.
struct PolyTunerState {
    static let holdSeconds = 1.2
    private(set) var confidenceByMidi: [Int: Double] = [:]
    private var lastSeenByMidi: [Int: Date] = [:]
    /// Fractional cents for the single strongest pitch, keyed
    /// by its nearest MIDI note (chord pitches are integer
    /// MIDI, so exact cents exist only for the primary).
    private(set) var primaryCentsByMidi: [Int: Double] = [:]

    mutating func ingest(chordPitches: [ChordPitch],
                         primary: DetectedPitch?,
                         now: Date) {
        for pitch in chordPitches {
            confidenceByMidi[pitch.midi] = min(
                1, max(0, pitch.confidence))
            lastSeenByMidi[pitch.midi] = now
        }
        if let primary {
            let nearest = Int(primary.midi.rounded())
            primaryCentsByMidi[nearest] =
                (primary.midi - Double(nearest)) * 100
            if confidenceByMidi[nearest] == nil {
                confidenceByMidi[nearest] =
                    min(1, max(0, primary.confidence))
                lastSeenByMidi[nearest] = now
            }
        }
        prune(now: now)
    }

    mutating func prune(now: Date) {
        let stale = lastSeenByMidi.filter {
            now.timeIntervalSince($0.value) > Self.holdSeconds
        }.map(\.key)
        for midi in stale {
            confidenceByMidi[midi] = nil
            lastSeenByMidi[midi] = nil
            primaryCentsByMidi[midi] = nil
        }
    }
}

/// Bridges the live pitch tracker to the poly tuner UI.
/// Chains onto `live.onPitchFrame` (note feedback keeps
/// receiving every frame) and enables chord analysis only
/// while attached; detach restores both.
@MainActor
final class PolyTunerModel: ObservableObject {
    @Published private(set) var confidenceByMidi: [Int: Double] = [:]
    @Published private(set) var primaryCentsByMidi: [Int: Double] = [:]
    private var state = PolyTunerState()
    private weak var live: LiveAudioController?
    private var previousHandler: (@MainActor (PitchFrame) -> Void)?
    private var attached = false
    private var lastPublish = Date.distantPast

    func attach(live: LiveAudioController) {
        guard !attached else { return }
        attached = true
        self.live = live
        previousHandler = live.onPitchFrame
        live.pitchTracker.wantsChordAnalysis = true
        live.onPitchFrame = { [weak self] frame in
            self?.previousHandler?(frame)
            self?.ingest(frame)
        }
    }

    /// - Parameter feedbackEnabled: chord analysis stays on
    ///   when play-along judging still needs it.
    func detach(feedbackEnabled: Bool) {
        guard attached else { return }
        attached = false
        live?.onPitchFrame = previousHandler
        previousHandler = nil
        live?.pitchTracker.wantsChordAnalysis = feedbackEnabled
        live = nil
        state = PolyTunerState()
        confidenceByMidi = [:]
        primaryCentsByMidi = [:]
    }

    private func ingest(_ frame: PitchFrame) {
        state.ingest(chordPitches: frame.chordPitches,
                     primary: frame.primary, now: Date())
        // ~10 Hz publish: frames arrive every ~5 ms hop.
        guard Date().timeIntervalSince(lastPublish) > 0.1
        else { return }
        lastPublish = Date()
        if confidenceByMidi != state.confidenceByMidi {
            confidenceByMidi = state.confidenceByMidi
        }
        if primaryCentsByMidi != state.primaryCentsByMidi {
            primaryCentsByMidi = state.primaryCentsByMidi
        }
    }
}

// MARK: - Top10 #5: per-note performance parameters

/// Extra per-note performance data beyond the score model
/// (velocity/techniques already live on Note and affect
/// playback). Stored on-device keyed by note UUID until the
/// render/export path can carry them; ranges are clamped on
/// every write. Mirrored by Tools/check_top10_1_5.py.
struct NotePerformanceParams: Codable, Equatable {
    /// -100...+100 ms onset shift.
    var timingOffsetMs: Double = 0
    /// 0.25...1.5 sounding-duration scale.
    var durationScale: Double = 1
    /// 0 soft / 1 normal / 2 hard pick attack.
    var pickAttack: Int = 1

    var isDefault: Bool { self == NotePerformanceParams() }

    func clamped() -> NotePerformanceParams {
        NotePerformanceParams(
            timingOffsetMs: min(100, max(-100,
                timingOffsetMs.isFinite ? timingOffsetMs : 0)),
            durationScale: min(1.5, max(0.25,
                durationScale.isFinite ? durationScale : 1)),
            pickAttack: min(2, max(0, pickAttack)))
    }
}

@MainActor
final class NotePerformanceStore: ObservableObject {
    private static let defaultsKey = "notePerformanceParams.v1"
    @Published private(set) var byNoteID:
        [String: NotePerformanceParams] = [:]

    init() {
        if let data = UserDefaults.standard
            .data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(
               [String: NotePerformanceParams].self, from: data) {
            byNoteID = decoded.mapValues { $0.clamped() }
        }
    }

    func params(for noteID: UUID) -> NotePerformanceParams {
        byNoteID[noteID.uuidString] ?? NotePerformanceParams()
    }

    func set(_ params: NotePerformanceParams, for noteID: UUID,
             persist: Bool = true) {
        let clamped = params.clamped()
        if clamped.isDefault {
            byNoteID[noteID.uuidString] = nil
        } else {
            byNoteID[noteID.uuidString] = clamped
        }
        if persist { save() }
    }

    func reset(for noteID: UUID) {
        byNoteID[noteID.uuidString] = nil
        save()
    }

    func save() {
        if let data = try? JSONEncoder().encode(byNoteID) {
            UserDefaults.standard.set(data,
                                      forKey: Self.defaultsKey)
        }
    }
}

/// Edit-panel section: dynamics presets + technique toggles
/// (immediate playback effect via the score model) plus the
/// stored timing/duration/attack parameters above.
struct NotePerformanceSection: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var perf: NotePerformanceStore
    @EnvironmentObject private var language: LanguageStore

    var body: some View {
        PanelSection(title: language.t(.notePerformance)) {
            if let note = store.selectedNote {
                dynamicsRow(note: note)
                techniqueRow(note: note)
                LabeledSlider(
                    label: language.t(.timingOffset),
                    value: binding(note.id, \.timingOffsetMs),
                    range: -100...100, format: "%.0f",
                    onCommit: { perf.save() })
                LabeledSlider(
                    label: language.t(.durationScale),
                    value: binding(note.id, \.durationScale),
                    range: 0.25...1.5, format: "%.2f",
                    onCommit: { perf.save() })
                Picker(language.t(.pickAttack),
                       selection: Binding(
                           get: { perf.params(for: note.id)
                               .pickAttack },
                           set: { value in
                               var params = perf.params(for: note.id)
                               params.pickAttack = value
                               perf.set(params, for: note.id)
                           })) {
                    Text(language.t(.pickAttackSoft)).tag(0)
                    Text(language.t(.pickAttackNormal)).tag(1)
                    Text(language.t(.pickAttackHard)).tag(2)
                }
                .pickerStyle(.segmented)
                Button(language.t(.resetNotePerf)) {
                    perf.reset(for: note.id)
                }
                .disabled(perf.params(for: note.id).isDefault)
            } else {
                Text(language.t(.selectNoteHint))
                    .font(Theme.hint)
                    .foregroundColor(Theme.secondaryText)
            }
            Text(language.t(.notePerfHint))
                .font(Theme.hint)
                .foregroundColor(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func binding(
        _ noteID: UUID,
        _ keyPath: WritableKeyPath<NotePerformanceParams, Double>)
        -> Binding<Double> {
        Binding(
            get: { perf.params(for: noteID)[keyPath: keyPath] },
            set: { value in
                var params = perf.params(for: noteID)
                params[keyPath: keyPath] = value
                // Persist on slider commit, not per drag tick.
                perf.set(params, for: noteID, persist: false)
            })
    }

    private func dynamicsRow(note: Note) -> some View {
        VStack(alignment: .leading, spacing: LayoutGrid.tightGap) {
            Text(language.t(.dynamicsLabel)
                 + " · " + Dynamics.name(velocity: note.velocity)
                 + " (\(note.velocity))")
                .font(Theme.metadata.bold())
                .foregroundColor(Theme.secondaryText)
            HStack(spacing: LayoutGrid.tightGap) {
                ForEach(Array(Dynamics.names.enumerated()),
                        id: \.offset) { index, name in
                    chip(label: name,
                         active: note.velocity
                             == Dynamics.velocities[index]) {
                        store.setSelectedNoteVelocity(
                            Dynamics.velocities[index])
                    }
                }
            }
        }
    }

    private func techniqueRow(note: Note) -> some View {
        HStack(spacing: LayoutGrid.tightGap) {
            ForEach([(Technique.accentuated, LKey.techAccent),
                     (.ghostNote, .techGhost),
                     (.staccato, .techStaccato),
                     (.letRing, .techLetRing),
                     (.palmMute, .techPalmMute)],
                    id: \.1) { technique, key in
                chip(label: language.t(key),
                     active: note.techniques.contains(technique)) {
                    store.toggleTechnique(technique)
                }
            }
        }
    }

    private func chip(label: String, active: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(Theme.controlLabelSmall.bold())
                .foregroundColor(active ? Theme.onAccent
                                 : Theme.text)
                .frame(maxWidth: .infinity,
                       minHeight: max(LayoutGrid.smallControl,
                                      LayoutGrid.touchTarget))
                .contentShape(Rectangle())
                .background(active ? Theme.accentOrange
                            : Theme.panelAlt)
                .cornerRadius(Theme.controlRadius)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
