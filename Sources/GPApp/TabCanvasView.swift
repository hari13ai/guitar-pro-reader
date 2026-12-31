import SwiftUI
import Darwin
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Scroll-performance probe, off unless `~/Downloads/instpro-perf.enabled`
/// exists at launch. When on, it auto-scrolls the score (slow and
/// fast, down and up) and appends one summary line per second to
/// `~/Downloads/instpro-perf.log`: process CPU%, display-link
/// frame intervals while scrolling, TabCanvasView body and
/// ScoreCanvasView draw counts/durations, scroll-offset
/// notifications vs quantized state writes. This is the
/// measurement harness for scroll-jank work; with the file absent
/// every hook is a single boolean check.
enum PerfProbe {
    static let enabled = FileManager.default.fileExists(
        atPath: NSHomeDirectory() + "/Downloads/instpro-perf.enabled")
    /// Set from TabCanvasView so summaries can segment by state.
    static var playing = false
    static var scrollY: Double = 0

    private struct Bucket {
        var count = 0
        var totalMs = 0.0
        var maxMs = 0.0
        mutating func add(_ ms: Double) {
            count += 1
            totalMs += ms
            maxMs = max(maxMs, ms)
        }
        var summary: String {
            count == 0 ? "n=0"
                : "n=\(count) avg=\(fmt(totalMs / Double(count)))"
                    + " max=\(fmt(maxMs)) tot=\(fmt(totalMs))"
        }
    }

    private static func fmt(_ v: Double) -> String {
        String(format: "%.2f", v)
    }

    private static var body = Bucket()
    private static var draw = Bucket()
    private static var cursor = Bucket()
    private static var offsetNotifs = 0
    private static var offsetWrites = 0
    private static var frames = 0
    private static var frameTotalMs = 0.0
    private static var frameMaxMs = 0.0
    private static var frameDropped = 0 // interval > 25 ms
    private static var frameBuckets = [Int](repeating: 0, count: 8)
    private static var lastFrameTime = 0.0
    private static var lastScrollTime = 0.0
    private static var lastFlush = CFAbsoluteTimeGetCurrent()
    private static var lastCpuSeconds = cpuSeconds()
    private static var started = false

    static func now() -> Double {
        enabled ? CFAbsoluteTimeGetCurrent() : 0
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec)
            + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec)
            + Double(usage.ru_stime.tv_usec) / 1e6
    }

    static func recordBody(since t0: Double) {
        guard enabled else { return }
        body.add((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    static func recordDraw(since t0: Double) {
        guard enabled else { return }
        draw.add((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    static func recordCursor(since t0: Double) {
        guard enabled else { return }
        cursor.add((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    static func recordOffset(write: Bool) {
        guard enabled else { return }
        offsetNotifs += 1
        if write { offsetWrites += 1 }
        lastScrollTime = CFAbsoluteTimeGetCurrent()
    }

    /// Display-link tick (macOS observer). Frame intervals only
    /// count while scrolling (offset moved in the last 150 ms)
    /// or playing, so idle vsync does not dilute the numbers.
    static func frameTick(at time: Double) {
        guard enabled else { return }
        if !started {
            started = true
            lastFlush = time
            lastCpuSeconds = cpuSeconds()
            log("=== perf probe start playing=\(playing) ===")
        }
        if lastFrameTime > 0,
           time - lastScrollTime < 0.15 || playing {
            let ms = (time - lastFrameTime) * 1000
            if ms < 250 {
                frames += 1
                frameTotalMs += ms
                frameMaxMs = max(frameMaxMs, ms)
                if ms > 25 { frameDropped += 1 }
                let edges = [8.5, 12.5, 16.7, 20.0, 25.0, 33.4, 50.0]
                var bucket = edges.count
                for (i, edge) in edges.enumerated() where ms <= edge {
                    bucket = i
                    break
                }
                frameBuckets[bucket] += 1
            }
        }
        lastFrameTime = time
        if time - lastFlush >= 1.0 {
            flush(at: time)
        }
    }

    private static func flush(at time: Double) {
        let wall = time - lastFlush
        let cpu = cpuSeconds()
        let cpuPct = wall > 0
            ? (cpu - lastCpuSeconds) / wall * 100 : 0
        lastFlush = time
        lastCpuSeconds = cpu
        let frameAvg = frames > 0
            ? frameTotalMs / Double(frames) : 0
        log("playing=\(playing ? 1 : 0) y=\(Int(scrollY))"
            + " cpu=\(fmt(cpuPct))%"
            + " frame n=\(frames) avg=\(fmt(frameAvg))"
            + " max=\(fmt(frameMaxMs)) drop>25=\(frameDropped)"
            + " hist=\(frameBuckets)"
            + " | body \(body.summary)"
            + " | draw \(draw.summary)"
            + " | cursor \(cursor.summary)"
            + " | offset notif=\(offsetNotifs) write=\(offsetWrites)")
        body = Bucket(); draw = Bucket(); cursor = Bucket()
        offsetNotifs = 0; offsetWrites = 0
        frames = 0; frameTotalMs = 0; frameMaxMs = 0
        frameDropped = 0
        frameBuckets = [Int](repeating: 0, count: 8)
    }

    static func log(_ line: String) {
        let url = URL(fileURLWithPath: NSHomeDirectory()
            + "/Downloads/instpro-perf.log")
        let text = line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(to: url, atomically: true,
                            encoding: .utf8)
        }
    }
}

/// Cache of typeset score labels. `context.draw(Text)` re-runs
/// text layout for every label on every row draw; fret numbers,
/// measure numbers, chord names and technique marks repeat
/// constantly across systems, so resolving each distinct
/// (text, font, color) once and redrawing the resolved glyphs
/// removes most of that layout from the scroll path (row draw
/// measured 2.5-5.5 ms, ~15 rows/s at fast scroll). Bounded:
/// cleared wholesale past the cap (lyrics/section names are
/// the unbounded inputs). Draw happens on the main thread;
/// the lock only guards against future off-main rendering.
enum ResolvedTextCache {
    struct Key: Hashable {
        var text: String
        var size: Double
        var weight: Font.Weight
        var design: Font.Design
        var italic: Bool
        var colorKey: String
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache:
        [Key: GraphicsContext.ResolvedText] = [:]
    private static let cap = 1024

    static func draw(context: inout GraphicsContext,
                     text: String, size: CGFloat,
                     weight: Font.Weight, design: Font.Design,
                     italic: Bool, color: Color, colorKey: String,
                     at point: CGPoint, anchor: UnitPoint) {
        let key = Key(text: text, size: Double(size),
                      weight: weight, design: design,
                      italic: italic, colorKey: colorKey)
        lock.lock()
        let cached = cache[key]
        lock.unlock()
        if let cached {
            context.draw(cached, at: point, anchor: anchor)
            return
        }
        var label = Text(text)
            .font(.system(size: size, weight: weight,
                          design: design))
            .foregroundColor(color)
        if italic { label = label.italic() }
        let resolved = context.resolve(label)
        lock.lock()
        if cache.count >= cap { cache.removeAll() }
        cache[key] = resolved
        lock.unlock()
        context.draw(resolved, at: point, anchor: anchor)
    }
}

/// Dark tab + staff canvas with chord names, repeat signs, section
/// labels, selection and loop shading, plus a separate 60 fps
/// playback-cursor layer.
///
/// Performance structure (this used to redraw the entire score in
/// one Canvas on every 30 Hz playback tick, which was the main
/// stutter source):
/// - Layout is cached in `TabLayoutBox` and only recomputed when the
///   score/track/width/zoom/display options actually change.
/// - The static score layer (`ScoreCanvasView`) is `Equatable` on a
///   cheap input snapshot (score revision, selection, tile, …) and
///   is a *tile*: its frame is only viewport + a few systems of
///   margin (not the full score height, whose raster alone could
///   exceed 100 MB on a long song; the tile area is capped), at a
///   quantized tile origin inside the scroll content. Scrolling
///   therefore just translates the cached tile raster in the
///   compositor (incremental offset, no repaint); the tile redraws
///   only when scrolling crosses a system boundary or the
///   notation/selection changes, and even then only the systems/
///   measures intersecting the tile are drawn. The tile margin is
///   one system above + one below the viewport (measured on
///   Shine On, 1100x700 viewport: the old 2+2-system margin drew
///   ~10 systems / 40 measures / ~850 draw ops into a 24.8 MB
///   Retina raster to show 4 systems; 1+1 draws ~7 systems into
///   ~18.5 MB). One system (177 pt at zoom 1) still dwarfs the
///   60 pt scroll-offset quantization, so a lagging offset source
///   cannot expose blank score.
/// - The scroll offset driving the tile comes from redundant
///   sources, because a single one proved unreliable: on macOS the
///   GeometryReader+PreferenceKey probe inside the scroll content
///   does not re-deliver while scrolling (scrolling is a compositor
///   translation of the document view, not a layout pass), so the
///   tile stayed parked over the first screenful and everything
///   past it rendered blank (Shine On: blank after ~36 measures =
///   the initial tile). `ScrollOffsetObserver` therefore also
///   observes the enclosing NSScrollView/UIScrollView directly,
///   the preference probe stays as a second source (any value it
///   does deliver is current geometry), follow/selection scrolling
///   pre-positions the tile from the known target, and the tile
///   margin (one system each side, still >> the 60 pt offset
///   quantization) keeps a lagging source from exposing blank
///   score.
/// - The cursor lives in `CursorOverlayView`, driven by a 60 fps
///   `TimelineView` interpolating from the audio clock
///   (`PlaybackController.interpolatedQuarter(at:)`); it moves
///   continuously instead of stepping per published tick, and only
///   that one small layer redraws per frame.
struct TabCanvasView: View {
    @ObservedObject var store: DocumentStore
    /// Deliberately NOT @ObservedObject: ObservableObject
    /// invalidation is per-object, so observing playback
    /// re-evaluated this whole view (layout resolve, LazyVStack
    /// diff, row inputs, gestures) on every 15 Hz coarse
    /// publish, even though the score only needs measure /
    /// play-state transitions. Those arrive via `onReceive`
    /// below, which fires without invalidating the body; the
    /// cursor layer observes playback itself.
    private let playback: PlaybackController
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Follow/selection scrolling jumps instead of animating
    /// when Reduce Motion is on.
    private func scrollAnimation(_ duration: Double) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: duration)
    }
    /// Measure where the current drag-select started.
    @State private var dragStartMeasure: Int? = nil
    /// Scroll content offset (quantized; drives visible-range culling).
    @State private var scrollOffset: CGPoint = .zero
    @State private var viewportSize: CGSize = CGSize(width: 800,
                                                     height: 600)
    /// Measure the follow/selection scroll anchor points at; set
    /// explicitly before scrolling so the anchor is the target
    /// measure, not wherever the playhead happens to be.
    @State private var anchorMeasure: Int? = nil
    /// Last follow-scroll target system + time, so a viewport
    /// too small for the comfort band cannot retrigger an
    /// animated scroll on every measure of the same system.
    @State private var lastFollowSystem: Int? = nil
    @State private var lastFollowTime = Date.distantPast
    /// Previous play state, to act only on the playing->paused
    /// transition (the $isPlaying publisher also delivers its
    /// current value on subscribe).
    @State private var wasPlaying = false
    @State private var layoutBox = TabLayoutBox()

    init(store: DocumentStore) {
        _store = ObservedObject(wrappedValue: store)
        playback = store.playback
    }

    var body: some View {
        GeometryReader { geometry in
            let perfT0 = PerfProbe.now()
            PerfProbe.playing = playback.isPlaying
            // Guard against zero/NaN geometry on first layout pass
            // (source of "Invalid view geometry" console warnings).
            let width = geometry.size.width.isFinite
                ? max(0, geometry.size.width) : 0
            let track = store.selectedTrack
            let resolved = layoutBox.resolve(
                store: store, availableWidth: width)
            let layout = resolved.layout
            let visible = visibleRange(layout: layout)
            // Windowed rows: only systems near the viewport are
            // instantiated (visible range is viewport + 1 system
            // each side; add 2 more each side so the 120 pt
            // offset quantization and fast flings cannot expose
            // blank score). LazyVStack was tried first, but it
            // retains every row it has ever instantiated: after
            // scrolling a long score the view tree held ~87 row
            // canvases (1.0 GB physical footprint measured on
            // Shine On), and every display cycle traversed all
            // of them (DisplayList preference reduction,
            // accessibility graph, lazy placements) -- sampled
            // main thread was ~40% SwiftUI graph render while
            // scrolling, body+draw under 9%. A bounded window
            // keeps per-frame graph cost independent of song
            // length and scroll history (alphaTab model).
            let windowFirst = max(0, visible.systems.lowerBound - 2)
            let windowLast = min(max(0, layout.systems.count - 1),
                                 visible.systems.upperBound + 2)
            let windowSystems = layout.systems.filter {
                $0.index >= windowFirst && $0.index <= windowLast
            }
            let content = ScrollViewReader { proxy in
            ScrollView(store.horizontalScroll ? [.horizontal] : [.vertical],
                       showsIndicators: true) {
                if let track {
                    ZStack(alignment: .topLeading) {
                        if store.horizontalScroll {
                            ScoreCanvasView(
                                inputs: scoreInputs(visible: visible),
                                track: track, layout: layout,
                                index: resolved.index,
                                measureStarts: store.measureStarts,
                                totalQuarters: store.cachedTotalQuarters,
                                measureCount: store.score.measureCount,
                                chordTimeline: store.chordTimeline,
                                feedback: store.feedback,
                                preferFlats: store.preferFlats,
                                keySignature: track.measures[safe:
                                    store.selection.measureIndex]?
                                    .keySignature ?? 0,
                                tileOrigin: visible.tileOrigin,
                                tileSize: visible.tileSize)
                                .equatable()
                                .offset(x: visible.tileOrigin.x,
                                        y: visible.tileOrigin.y)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        } else {
                            // Per-system windowed rows (see
                            // windowSystems above): each row is an
                            // Equatable Canvas positioned at its
                            // system offset; rows leaving the
                            // window are destroyed, freeing their
                            // rasters. Crossing a system boundary
                            // creates at most one new row.
                            ForEach(windowSystems, id: \.index) {
                                system in
                                ScoreCanvasView(
                                    inputs: rowInputs(system: system),
                                    track: track, layout: layout,
                                    index: resolved.index,
                                    measureStarts: store.measureStarts,
                                    totalQuarters:
                                        store.cachedTotalQuarters,
                                    measureCount:
                                        store.score.measureCount,
                                    chordTimeline: store.chordTimeline,
                                    feedback: store.feedback,
                                    preferFlats: store.preferFlats,
                                    keySignature: track.measures[safe:
                                        system.firstMeasure]?
                                        .keySignature ?? 0,
                                    tileOrigin: CGPoint(
                                        x: 0, y: system.y),
                                    tileSize: CGSize(
                                        width: layout.contentWidth,
                                        height: system.height))
                                    .equatable()
                                    .offset(x: 0, y: system.y)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        CursorOverlayView(store: store,
                                          playback: playback,
                                          layout: layout,
                                          stringCount: track.stringCount)
                    }
                    // alignment is load-bearing: the ZStack's
                    // intrinsic height is one row (windowed rows
                    // are offset, offsets do not affect layout;
                    // the cursor layer is empty when paused at
                    // quarter 0), so the default center alignment
                    // would park the rows at contentHeight/2 and
                    // the viewport would show blank score.
                    .frame(width: max(1, layout.contentWidth),
                           height: max(1, layout.contentHeight),
                           alignment: .topLeading)
                    // No full-height background layer here: it was
                    // a contentWidth x contentHeight (~15k pt)
                    // layer in every display cycle. The
                    // ScrollView's own background (same color)
                    // covers the viewport and overscroll.
                    .contentShape(Rectangle())
                    .accessibilityHint(language.t(.tipScoreCanvas))
                    // Deliberately NOT .focusable(): SwiftUI
                    // installs an NSAutomaticFocusRing layer
                    // sized to the whole scroll document
                    // (measured 1302x15421 pt on Shine On) and
                    // CoreAnimation copied that layer's image
                    // on every transaction commit -- main
                    // thread 100% in CA::Render::copy_image /
                    // memmove, display link throttled to
                    // ~2 Hz whenever the window was visible,
                    // i.e. scrolling itself. Keyboard input
                    // is handled by ContentView's global
                    // key monitor, not by score focus.
                    // Single tap: select beat + preview, fired
                    // immediately (audit B12: one tap handler).
                    .onTapGesture { location in
                        handleTap(location, layout: layout, track: track)
                    }
                    // Double tap: play from that measure. Simultaneous
                    // on purpose: the alternative (onTapGesture
                    // count 1 + count 2) makes SwiftUI hold every
                    // single tap for the double-tap window before
                    // selecting/previewing, which makes click-to-
                    // preview feel broken. Trade-off of simultaneous:
                    // a double tap also delivers the two single taps
                    // (select + a short preview blip) before playback
                    // starts from the measure.
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { value in
                                handleDoubleTap(value.location,
                                                layout: layout)
                            })
                    // Drag across measures to select + loop them.
                    // Simultaneous so vertical scrolling still works;
                    // a plain tap never reaches the 24 pt threshold.
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 24)
                            .onChanged { value in
                                handleDrag(value, layout: layout,
                                           track: track)
                            }
                            .onEnded { _ in
                                dragStartMeasure = nil
                            })
                    .background {
                        // Offset source: observes the enclosing
                        // platform scroll view, which reports every
                        // scroll movement even when SwiftUI geometry
                        // does not. (A GeometryReader+PreferenceKey
                        // probe used to sit here as a second source;
                        // its global frame changed on every scrolled
                        // pixel, firing layout/preference work per
                        // frame over the full-height document view.)
                        ScrollOffsetObserver(
                            onOffset: { offset in
                                updateScrollOffset(offset)
                            },
                            onUserScroll: {
                                // Manual scroll during playback
                                // disengages follow (Logic/GP
                                // behavior): otherwise the next
                                // measure's follow scrollTo yanks
                                // the score back to the playhead
                                // and manual scrolling feels broken.
                                // The follow toggle shows the new
                                // state; re-enable it to resume.
                                if playback.isPlaying,
                                   store.followPlayback {
                                    store.followPlayback = false
                                }
                            })
                        .frame(width: 1, height: 1)
                    }
                    .overlay(alignment: .topLeading) {
                        Color.clear.frame(width: 1, height: 1)
                            .id("cursorAnchor")
                            .offset(cursorAnchorOffset(layout: layout))
                    }
                } else {
                    Text(language.t(.noTrack))
                        .foregroundColor(Theme.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .background(Theme.background)
            // Measure/play transitions via publishers, not
            // observation: these fire once per measure / toggle
            // without invalidating this view at the 15 Hz
            // coarse-publish rate (see `playback` above). The
            // closures capture layout/offset/viewport from the
            // latest body pass, which is current whenever any
            // of those inputs changed (each change re-renders).
            .onReceive(playback.$currentMeasure) { measure in
                guard store.followPlayback, playback.isPlaying,
                      let system = layout.system(forMeasure: measure)
                else { return }
                // Follow only when the cursor system nears the
                // edge it is heading for, instead of re-centering
                // on every measure. The margin must stay well
                // under the viewport: the old one-system-height
                // predictive margin made the comfort band
                // unsatisfiable whenever the viewport was under
                // two systems tall (bottom panel open), so every
                // measure retriggered a 0.45 s animated scroll.
                let comfortablyVisible: Bool
                if store.horizontalScroll {
                    let placement = layout.measurePlacement(forMeasure: measure)
                    let x = placement?.x ?? 0
                    let margin = min(160, viewportSize.width * 0.2)
                    comfortablyVisible = x >= scrollOffset.x + 40
                        && x <= scrollOffset.x + viewportSize.width - margin
                } else {
                    // Capped so a just-centered system always
                    // satisfies the band (margin <= half the
                    // slack around it), at any viewport height.
                    let margin = min(60, max(0,
                        (viewportSize.height - system.height) / 2))
                    comfortablyVisible = system.y >= scrollOffset.y - 20
                        && system.y + system.height
                            <= scrollOffset.y + viewportSize.height - margin
                }
                guard !comfortablyVisible else { return }
                // One follow scroll per system per second at
                // most, whatever the viewport geometry says.
                let now = Date()
                if lastFollowSystem == system.index,
                   now.timeIntervalSince(lastFollowTime) < 1 {
                    return
                }
                lastFollowSystem = system.index
                lastFollowTime = now
                anchorMeasure = measure
                // Pre-position the tile at the scroll target so it
                // is already drawn when the animation lands, even
                // if the offset sources lag behind the animation.
                estimateScrollOffset(toMeasure: measure, layout: layout)
                // Next runloop, same as the selection path: the
                // anchor offset must move to the target measure
                // before scrollTo reads it, or it scrolls to the
                // previous measure while the tile is pre-positioned
                // at the target (blank/misaligned score).
                DispatchQueue.main.async {
                    withAnimation(scrollAnimation(0.35)) {
                        proxy.scrollTo("cursorAnchor", anchor: .center)
                    }
                }
            }
            .onReceive(playback.$isPlaying) { playing in
                PerfProbe.playing = playing
                let wasPlayingBefore = wasPlaying
                wasPlaying = playing
                // Space pause returns the playhead to the start
                // point without moving the selection; if that
                // point is off-screen, bring it back into view.
                guard wasPlayingBefore, !playing,
                      let system = layout.system(
                        forMeasure: playback.currentMeasure)
                else { return }
                let visible: Bool
                if store.horizontalScroll {
                    let x = layout.measurePlacement(forMeasure: playback.currentMeasure)?.x ?? 0
                    visible = x >= scrollOffset.x
                        && x <= scrollOffset.x + viewportSize.width - 80
                } else {
                    visible = system.y >= scrollOffset.y
                        && system.y + system.height <= scrollOffset.y + viewportSize.height
                }
                guard !visible else { return }
                anchorMeasure = playback.currentMeasure
                estimateScrollOffset(toMeasure: playback.currentMeasure,
                                     layout: layout)
                DispatchQueue.main.async {
                    withAnimation(scrollAnimation(0.35)) {
                        proxy.scrollTo("cursorAnchor", anchor: .center)
                    }
                }
            }
            .onChange(of: store.selection.measureIndex) { measure in
                // Arrow-key measure jumps / section jumps while
                // paused: keep the target measure on screen. Taps
                // and drags land on visible measures, so the band
                // check leaves those alone.
                guard !playback.isPlaying,
                      let system = layout.system(forMeasure: measure)
                else { return }
                let visible: Bool
                if store.horizontalScroll {
                    let x = layout.measurePlacement(forMeasure: measure)?.x ?? 0
                    visible = x >= scrollOffset.x
                        && x <= scrollOffset.x + viewportSize.width - 80
                } else {
                    visible = system.y >= scrollOffset.y
                        && system.y + system.height <= scrollOffset.y + viewportSize.height
                }
                guard !visible else { return }
                anchorMeasure = measure
                estimateScrollOffset(toMeasure: measure, layout: layout)
                // Next runloop: the anchor offset must move to the
                // target measure before scrollTo reads it.
                DispatchQueue.main.async {
                    withAnimation(scrollAnimation(0.35)) {
                        proxy.scrollTo("cursorAnchor", anchor: .center)
                    }
                }
            }
            }
            .gesture(
                MagnificationGesture()
                    .onEnded { value in
                        store.zoom = min(2.5, max(0.5, store.zoom * value))
                    }
            )
            .onAppear { viewportSize = geometry.size }
            .onChange(of: geometry.size) { size in
                viewportSize = size
            }
            PerfProbe.recordBody(since: perfT0)
            return content
        }
    }

    /// Single funnel for every scroll-offset source (platform
    /// scroll-view observer, preference probe, follow/selection
    /// estimates). Quantized to 120 pt steps: the visible range only
    /// changes at system granularity, so there is no need to
    /// re-evaluate this view per scrolled pixel.
    private func updateScrollOffset(_ offset: CGPoint) {
        guard offset.x.isFinite, offset.y.isFinite else { return }
        let quantized = CGPoint(
            x: max(0, (offset.x / 120).rounded() * 120),
            y: max(0, (offset.y / 120).rounded() * 120))
        PerfProbe.scrollY = Double(offset.y)
        PerfProbe.recordOffset(write: quantized != scrollOffset)
        if quantized != scrollOffset {
            scrollOffset = quantized
        }
    }

    /// Estimated offset after centering `measure`, used to
    /// pre-position the tile before a programmatic scroll lands.
    /// The observer/preference sources correct it with the real
    /// offset as the scroll proceeds.
    private func estimateScrollOffset(toMeasure measure: Int,
                                      layout: TabLayout) {
        if store.horizontalScroll {
            let x = layout.measurePlacement(forMeasure: measure)?.x ?? 0
            updateScrollOffset(CGPoint(
                x: x - viewportSize.width / 2, y: scrollOffset.y))
        } else if let system = layout.system(forMeasure: measure) {
            updateScrollOffset(CGPoint(
                x: scrollOffset.x,
                y: system.y + system.height / 2
                    - viewportSize.height / 2))
        }
    }

    /// Visible system + measure ranges and the static-layer tile,
    /// used to cull drawing and bound the raster size. The tile is
    /// the viewport plus one system above/below (vertical) / 800 pt
    /// (horizontal) of margin, capped by area so the raster stays
    /// bounded on wide windows / high zoom; the drawn range is the
    /// systems/measures actually intersecting the tile (horizontal
    /// keeps a two-measure rounding margin for labels overflowing
    /// into the tile), derived from the layout geometry rather
    /// than assuming uniform system height.
    private func visibleRange(layout: TabLayout)
        -> (systems: ClosedRange<Int>, measures: ClosedRange<Int>,
            tileOrigin: CGPoint, tileSize: CGSize) {
        guard !layout.systems.isEmpty, !layout.measures.isEmpty else {
            return (0...0, 0...0, .zero,
                    CGSize(width: max(1, layout.contentWidth),
                           height: max(1, layout.contentHeight)))
        }
        // ~3.2M pt^2 worst case (about 51 MB at 2x, transiently
        // during a tile redraw; steady state is one tile).
        let maxTileArea: CGFloat = 3_200_000
        if store.horizontalScroll {
            let desired = viewportSize.width + 800
            let areaCap = maxTileArea / max(1, layout.contentHeight)
            let tileWidth = min(
                layout.contentWidth,
                max(min(desired, areaCap),
                    min(layout.contentWidth, viewportSize.width + 400)))
            // Covering the viewport is a hard constraint: when
            // the area cap shrinks the tile, sacrifice left
            // margin before leaving the right edge blank.
            let desiredOriginX = ((scrollOffset.x - 400) / 400)
                .rounded(.down) * 400
            let minOriginX = max(
                0, scrollOffset.x + viewportSize.width - tileWidth)
            let maxOriginX = max(
                0, min(scrollOffset.x,
                       layout.contentWidth - tileWidth))
            let originX = min(max(desiredOriginX, minOriginX),
                              max(maxOriginX, minOriginX))
            let left = originX
            let right = originX + tileWidth
            var first = layout.measures.count - 1
            var last = 0
            for placement in layout.measures
            where placement.x + placement.width >= left
                && placement.x <= right {
                first = min(first, placement.measureIndex)
                last = max(last, placement.measureIndex)
            }
            if last < first {
                // Stale offset outside the content: draw the
                // nearest screenful, never the whole score.
                let nearest = layout.measures.min {
                    abs($0.x - scrollOffset.x)
                        < abs($1.x - scrollOffset.x)
                }?.measureIndex ?? 0
                first = nearest; last = nearest
            }
            first = max(0, first - 2)
            last = min(layout.measures.count - 1, last + 2)
            return (0...(layout.systems.count - 1), first...last,
                    CGPoint(x: originX, y: 0),
                    CGSize(width: tileWidth,
                           height: layout.contentHeight))
        }
        let systemHeight = max(1, layout.systems[0].height)
        let desired = viewportSize.height + 2 * systemHeight
        let areaCap = maxTileArea / max(1, layout.contentWidth)
        let tileHeight = min(
            layout.contentHeight,
            max(min(desired, areaCap),
                min(layout.contentHeight,
                    viewportSize.height + systemHeight)))
        // One system of margin above the viewport, one below --
        // but covering the viewport is a hard constraint: when
        // the area cap shrinks the tile, sacrifice top margin
        // before leaving the bottom blank.
        let desiredOriginY = (floor(scrollOffset.y / systemHeight)
            - 1) * systemHeight
        let minOriginY = max(
            0, scrollOffset.y + viewportSize.height - tileHeight)
        let maxOriginY = max(
            0, min(scrollOffset.y, layout.contentHeight - tileHeight))
        let originY = min(max(desiredOriginY, minOriginY),
                          max(maxOriginY, minOriginY))
        let tileBottom = originY + tileHeight
        var firstSystem = layout.systems.count - 1
        var lastSystem = 0
        for system in layout.systems
        where system.y + system.height >= originY
            && system.y <= tileBottom {
            firstSystem = min(firstSystem, system.index)
            lastSystem = max(lastSystem, system.index)
        }
        if lastSystem < firstSystem {
            // Stale offset outside the content: draw the nearest
            // screenful, never the whole score.
            let nearest = layout.systems.min {
                abs($0.y - scrollOffset.y)
                    < abs($1.y - scrollOffset.y)
            }?.index ?? 0
            firstSystem = nearest
            lastSystem = nearest
        }
        // No +-1 system padding: those systems lie entirely
        // outside the tile raster (all system content, lyrics and
        // hairpins included, is inside the system height), so
        // drawing them was pure clipped overdraw -- roughly two
        // extra systems of text/path work per tile redraw.
        return (firstSystem...lastSystem,
                layout.systems[firstSystem].firstMeasure
                    ... layout.systems[lastSystem].lastMeasure,
                CGPoint(x: 0, y: originY),
                CGSize(width: layout.contentWidth, height: tileHeight))
    }

    private func scoreInputs(
        visible: (systems: ClosedRange<Int>,
                  measures: ClosedRange<Int>,
                  tileOrigin: CGPoint, tileSize: CGSize))
        -> ScoreCanvasView.Inputs {
        ScoreCanvasView.Inputs(
            scoreRevision: store.scoreRevision,
            trackIndex: store.selectedTrackIndex,
            layoutKey: layoutBox.key,
            visibleSystems: visible.systems,
            visibleMeasures: visible.measures,
            showChords: store.showChords,
            showStaff: store.showStaff,
            showTechniques: store.showTechniques,
            selection: store.selection,
            selectedRange: store.selectedMeasureRange,
            loopEnabled: store.loopEnabled,
            loopStartMeasure: store.loopStartMeasure,
            loopEndMeasure: store.loopEndMeasure,
            transpose: store.transpose,
            capoSimulation: store.capoSimulation,
            issueIndexes: store.issueMeasureIndexes,
            // Dirty-row marking: only verdicts inside the
            // tile's measures can change this tile's drawing.
            feedbackVersion: store.feedback.rowVerdictVersion(
                measures: visible.measures),
            feedbackEnabled: store.feedback.isEnabled,
            tileOriginX: Double(visible.tileOrigin.x),
            tileOriginY: Double(visible.tileOrigin.y),
            tileWidth: Double(visible.tileSize.width),
            tileHeight: Double(visible.tileSize.height))
    }

    /// Inputs for one virtualized system row. Selection / range /
    /// loop are scoped to the row so moving the selection redraws
    /// at most two rows instead of every instantiated row.
    private func rowInputs(system: TabLayout.SystemPosition)
        -> ScoreCanvasView.Inputs {
        let measures = system.firstMeasure...system.lastMeasure
        let selectionInRow = measures.contains(
            store.selection.measureIndex)
        let rangeInRow = store.selectedMeasureRange.map {
            $0.overlaps(measures)
        } ?? false
        let loopInRow = store.loopEnabled
            && store.loopStartMeasure <= system.lastMeasure
            && store.loopEndMeasure >= system.firstMeasure
        return ScoreCanvasView.Inputs(
            scoreRevision: store.scoreRevision,
            trackIndex: store.selectedTrackIndex,
            layoutKey: layoutBox.key,
            visibleSystems: system.index...system.index,
            visibleMeasures: measures,
            showChords: store.showChords,
            showStaff: store.showStaff,
            showTechniques: store.showTechniques,
            selection: selectionInRow ? store.selection
                : Selection(measureIndex: -1),
            selectedRange: rangeInRow
                ? store.selectedMeasureRange : nil,
            loopEnabled: loopInRow,
            // Scoped like selection/range: unscoped loop bounds
            // and the full-song issue set made every row's
            // Equatable compare (and redraw on loop edits)
            // song-sized instead of row-sized.
            loopStartMeasure: loopInRow
                ? store.loopStartMeasure : -1,
            loopEndMeasure: loopInRow
                ? store.loopEndMeasure : -1,
            transpose: store.transpose,
            capoSimulation: store.capoSimulation,
            issueIndexes: store.issueMeasureIndexes
                .intersection(measures),
            // Dirty-row marking (alphaTab firstChangedMasterBar
            // model): a verdict in another row no longer
            // redraws this row; only this row's measures count.
            feedbackVersion: store.feedback.rowVerdictVersion(
                measures: measures),
            feedbackEnabled: store.feedback.isEnabled,
            tileOriginX: 0,
            tileOriginY: system.y,
            tileWidth: layoutBoxWidth,
            tileHeight: system.height)
    }

    /// Content width of the cached layout (row tile width input).
    private var layoutBoxWidth: Double {
        layoutBox.cachedContentWidth
    }

    /// Anchor for follow-scrolling, quantized to the current measure
    /// so it only moves when the measure changes.
    private func cursorAnchorOffset(layout: TabLayout) -> CGSize {
        // Every programmatic scroll sets anchorMeasure first;
        // the selection is only the resting position. (Reading
        // the playhead here would need this view to re-render
        // on playback publishes, which it deliberately does not.)
        let measure = anchorMeasure ?? store.selection.measureIndex
        guard let placement = layout.measurePlacement(forMeasure: measure),
              let system = layout.system(forMeasure: measure)
        else { return .zero }
        return CGSize(
            width: min(max(0, placement.x),
                       max(0, layout.contentWidth - 1)),
            height: min(max(0, system.y + system.height / 2),
                        max(0, layout.contentHeight - 1)))
    }

    private func measureIndex(at location: CGPoint,
                              layout: TabLayout) -> Int? {
        guard let system = layout.systems.first(where: {
            location.y >= $0.y && location.y <= $0.y + $0.height
        }) else { return nil }
        let candidates = layout.measures.filter {
            $0.systemIndex == system.index
        }
        return candidates.min {
            abs($0.x + $0.width / 2 - location.x)
                < abs($1.x + $1.width / 2 - location.x)
        }?.measureIndex
    }

    private func handleDrag(_ value: DragGesture.Value,
                            layout: TabLayout, track: Track) {
        if dragStartMeasure == nil {
            dragStartMeasure = measureIndex(at: value.startLocation,
                                            layout: layout)
        }
        guard let start = dragStartMeasure,
              let current = measureIndex(at: value.location,
                                         layout: layout) else { return }
        store.selectMeasureRange(from: start, to: current)
    }

    private func handleTap(_ location: CGPoint, layout: TabLayout,
                           track: Track) {
        guard let hit = layout.beat(atX: location.x, y: location.y,
                                    trackIndex: store.selectedTrackIndex),
              let system = layout.system(forMeasure: hit.measureIndex)
        else { return }
        let string = layout.string(atY: location.y, system: system,
                                   stringCount: track.stringCount)
        store.select(measureIndex: hit.measureIndex,
                     beatIndex: hit.beatIndex,
                     voiceIndex: hit.voiceIndex, string: string)
        // Preview the tapped note, transpose applied (audit B18).
        if let beat = store.selectedBeat,
           let note = beat.notes.first(where: { $0.string == string })
            ?? beat.notes.first {
            guard let openPitch = track.tuning[safe: note.string - 1]
            else { return }
            let pitch = openPitch + track.capo + note.fret
            store.previewPitch(pitch, string: note.string, fret: note.fret)
        }
    }

    private func handleDoubleTap(_ location: CGPoint,
                                 layout: TabLayout) {
        guard let measure = measureIndex(at: location, layout: layout)
        else { return }
        store.playFromMeasure(measure)
    }

    /// Transpose a chord name's root (and slash bass) for display.
    static func transposeChordName(_ name: String, by semitones: Int,
                                   preferFlats: Bool) -> String {
        guard semitones != 0, !name.isEmpty else { return name }
        let roots: [(String, Int)] = [
            ("C#", 1), ("Db", 1), ("D#", 3), ("Eb", 3), ("F#", 6),
            ("Gb", 6), ("G#", 8), ("Ab", 8), ("A#", 10), ("Bb", 10),
            ("C", 0), ("D", 2), ("E", 4), ("F", 5), ("G", 7),
            ("A", 9), ("B", 11),
        ]
        func transposePart(_ part: String) -> String {
            for (root, pitchClass) in roots where part.hasPrefix(root) {
                let suffix = String(part.dropFirst(root.count))
                // Avoid treating e.g. "E" of "Eb..." twice: longest
                // roots are checked first above.
                return PitchName.name(pitchClass: pitchClass + semitones,
                                      preferFlats: preferFlats) + suffix
            }
            return part
        }
        let parts = name.split(separator: "/", maxSplits: 1)
        if parts.count == 2 {
            return transposePart(String(parts[0])) + "/"
                + transposePart(String(parts[1]))
        }
        return transposePart(name)
    }
}

/// Static notation layer. `Equatable` on a cheap input snapshot so
/// SwiftUI skips re-rendering it on playback ticks / unrelated store
/// changes; drawing itself is culled to the visible systems.
struct ScoreCanvasView: View, Equatable {
    struct Inputs: Equatable {
        var scoreRevision: Int
        var trackIndex: Int
        var layoutKey: String
        var visibleSystems: ClosedRange<Int>
        var visibleMeasures: ClosedRange<Int>
        var showChords: Bool
        var showStaff: Bool
        var showTechniques: Bool
        var selection: Selection
        var selectedRange: ClosedRange<Int>?
        var loopEnabled: Bool
        var loopStartMeasure: Int
        var loopEndMeasure: Int
        var transpose: Int
        var capoSimulation: Int
        var issueIndexes: Set<Int>
        var feedbackVersion: Int
        var feedbackEnabled: Bool
        var tileOriginX: Double
        var tileOriginY: Double
        var tileWidth: Double
        var tileHeight: Double
    }

    var inputs: Inputs
    var track: Track
    var layout: TabLayout
    var index: TabLayoutIndex
    var measureStarts: [Double]
    var totalQuarters: Double
    var measureCount: Int
    var chordTimeline: [ChordEvent]
    var feedback: FeedbackController
    var preferFlats: Bool
    var keySignature: Int
    var tileOrigin: CGPoint
    var tileSize: CGSize

    static func == (lhs: ScoreCanvasView, rhs: ScoreCanvasView) -> Bool {
        // Everything that can change the drawing is represented in
        // `inputs` (score content via scoreRevision, layout via
        // layoutKey, feedback verdicts via feedbackVersion); the
        // remaining stored values are derived from those.
        lhs.inputs == rhs.inputs
    }

    var body: some View {
        // Tile-sized canvas: drawing happens in content coordinates
        // translated by the tile origin, so the raster is bounded
        // by viewport + margin regardless of song length.
        Canvas { context, size in
            let perfT0 = PerfProbe.now()
            var context = context
            context.translateBy(x: -tileOrigin.x, y: -tileOrigin.y)
            draw(context: context, size: size,
                 track: track, layout: layout)
            PerfProbe.recordDraw(since: perfT0)
        }
        .frame(width: max(1, tileSize.width),
               height: max(1, tileSize.height))
    }

    private func draw(context: GraphicsContext, size: CGSize,
                      track: Track, layout: TabLayout) {
        var context = context
        let starts = measureStarts
        let stringCount = track.stringCount
        let flat = preferFlats

        // String names (highest first) in the left margin of every
        // visible system (previously only the first system, so they
        // vanished once scrolled).
        for system in layout.systems
        where inputs.visibleSystems.contains(system.index) {
            for index in 0..<min(stringCount, track.tuning.count) {
                let pitch = track.tuning[index] + track.capo
                let name = PitchName.name(pitchClass: pitch,
                                          preferFlats: flat)
                drawLabel(context: &context, name, size: 11,
                          design: .monospaced,
                          color: Theme.secondaryText,
                          colorKey: "secondary",
                          at: CGPoint(x: layout.leftMargin - 36,
                                y: system.y + layout.staffTopPadding
                                    + CGFloat(index)
                                        * layout.stringSpacing),
                    anchor: .trailing)
            }
        }

        for system in layout.systems
        where inputs.visibleSystems.contains(system.index) {
            let tabTop = system.y + layout.staffTopPadding
            // Staff lines
            if inputs.showStaff {
                let staffTop = system.y + (inputs.showChords ? 44 : 26)
                var staffPath = Path()
                for line in 0..<5 {
                    let y = staffTop + CGFloat(line) * 7
                    staffPath.move(to: CGPoint(
                        x: layout.leftMargin, y: y))
                    staffPath.addLine(to: CGPoint(
                        x: system.endX, y: y))
                }
                context.stroke(staffPath,
                               with: .color(Theme.staffLine),
                               lineWidth: 0.8)
                // Clef label
                let clef = track.tuning.max().map { $0 < 50 } == true
                    ? "F" : "G"
                drawLabel(context: &context, clef, size: 20,
                          weight: .bold, design: .serif,
                          color: Theme.secondaryText,
                          colorKey: "secondary",
                          at: CGPoint(x: layout.leftMargin - 16,
                                y: staffTop + 14), anchor: .center)
            }
            // Tab lines (one batched path, not a stroke per line)
            var tabPath = Path()
            for line in 0..<stringCount {
                let y = tabTop + CGFloat(line) * layout.stringSpacing
                tabPath.move(to: CGPoint(x: layout.leftMargin, y: y))
                tabPath.addLine(to: CGPoint(x: system.endX, y: y))
            }
            context.stroke(tabPath, with: .color(Theme.tabLine),
                           lineWidth: 0.8)
            if system.firstMeasure == 0 {
                // GP-style vertical T/A/B in its own column between
                // the tuning names and the staff lines.
                let tabHeight = CGFloat(max(1, stringCount - 1))
                    * layout.stringSpacing
                for (offset, letter) in ["T", "A", "B"].enumerated() {
                    drawLabel(context: &context, letter, size: 11,
                              weight: .bold,
                              color: Theme.secondaryText,
                              colorKey: "secondary",
                              at: CGPoint(
                            x: layout.leftMargin - 16,
                            y: tabTop + tabHeight
                                * CGFloat(offset + 1) / 4),
                        anchor: .center)
                }
            }
        }

        // Measure-range selection shading.
        if let range = inputs.selectedRange {
            for placement in layout.measures
            where range.contains(placement.measureIndex)
                && inputs.visibleMeasures.contains(placement.measureIndex) {
                guard let system = layout.system(
                    forMeasure: placement.measureIndex) else { continue }
                let rect = CGRect(
                    x: placement.x,
                    y: system.y + layout.staffTopPadding - 6,
                    width: placement.width,
                    height: CGFloat(stringCount - 1)
                        * layout.stringSpacing + 12)
                context.fill(Path(rect),
                             with: .color(Theme.accentOrange.opacity(0.16)))
            }
        }

        // Loop shading
        if inputs.loopEnabled {
            let loopStart = starts[safe: inputs.loopStartMeasure] ?? 0
            let endMeasure = min(inputs.loopEndMeasure,
                                 measureCount - 1)
            var loopEnd = totalQuarters
            if let measure = track.measures[safe: endMeasure],
               let start = starts[safe: endMeasure] {
                loopEnd = start + measure.quarterNotes
            }
            for system in layout.systems
            where inputs.visibleSystems.contains(system.index) {
                let systemStart = starts[safe: system.firstMeasure] ?? 0
                let lastMeasure = track.measures[safe: system.lastMeasure]
                let systemEnd = (starts[safe: system.lastMeasure] ?? 0)
                    + (lastMeasure?.quarterNotes ?? 0)
                let overlapStart = max(loopStart, systemStart)
                let overlapEnd = min(loopEnd, systemEnd)
                guard overlapEnd > overlapStart else { continue }
                if let c1 = layout.cursorPosition(
                        quarter: overlapStart,
                        trackIndex: inputs.trackIndex),
                   let c2 = layout.cursorPosition(
                        quarter: overlapEnd,
                        trackIndex: inputs.trackIndex) {
                    let x1 = c1.x
                    let x2 = c2.x
                    let rect = CGRect(
                        x: x1, y: system.y + layout.staffTopPadding - 6,
                        width: max(2, x2 - x1),
                        height: CGFloat(stringCount - 1) * layout.stringSpacing + 12)
                    context.fill(Path(rect),
                                 with: .color(Theme.loopShade))
                }
            }
        }

        let issueMeasures = inputs.issueIndexes
        // Chord-name collision state per system (stagger levels).
        var chordLevelRight: [Int: [CGFloat]] = [:]
        // Measures
        for placement in layout.measures
        where inputs.visibleMeasures.contains(placement.measureIndex) {
            let measureIndex = placement.measureIndex
            guard let measure = track.measures[safe: measureIndex] else { continue }
            let systemY = layout.system(forMeasure: measureIndex)?.y ?? 0
            let tabTop = systemY + layout.staffTopPadding
            let tabBottom = tabTop + CGFloat(stringCount - 1) * layout.stringSpacing

            // Bar line
            var bar = Path()
            bar.move(to: CGPoint(x: placement.x, y: tabTop))
            bar.addLine(to: CGPoint(x: placement.x, y: tabBottom))
            context.stroke(bar, with: .color(Theme.barLine), lineWidth: 1)
            if measureIndex == track.measures.count - 1 {
                var endBar = Path()
                let endX = placement.x + placement.width
                endBar.move(to: CGPoint(x: endX - 4, y: tabTop))
                endBar.addLine(to: CGPoint(x: endX - 4, y: tabBottom))
                endBar.move(to: CGPoint(x: endX, y: tabTop))
                endBar.addLine(to: CGPoint(x: endX, y: tabBottom))
                context.stroke(endBar, with: .color(Theme.barLine),
                               lineWidth: 1)
            }

            // Duration-error red line under the measure.
            if issueMeasures.contains(measureIndex) {
                var issue = Path()
                issue.move(to: CGPoint(x: placement.x + 2,
                                       y: tabBottom + 24))
                issue.addLine(to: CGPoint(
                    x: placement.x + placement.width - 2,
                    y: tabBottom + 24))
                context.stroke(
                    issue,
                    with: .color(Color(red: 0.85, green: 0.30,
                                       blue: 0.28)),
                    lineWidth: 2)
            }

            // Repeat signs
            if measure.repeatStart {
                drawRepeat(context: &context, x: placement.x + 3,
                           top: tabTop, bottom: tabBottom, start: true)
            }
            if measure.repeatEndCount > 0 {
                drawRepeat(context: &context,
                           x: placement.x + placement.width - 3,
                           top: tabTop, bottom: tabBottom, start: false)
                drawLabel(context: &context,
                          "×\(measure.repeatEndCount)", size: 10,
                          weight: .bold, color: Theme.accent,
                          colorKey: "accent",
                          at: CGPoint(x: placement.x + placement.width - 14,
                                y: tabTop - 8), anchor: .trailing)
            }
            if measure.alternateEndings != 0 {
                let label = (1...8).filter {
                    measure.alternateEndings & (1 << ($0 - 1)) != 0
                }.map(String.init).joined(separator: ",") + "."
                drawLabel(context: &context, label, size: 10,
                          weight: .bold, color: Theme.accent,
                          colorKey: "accent",
                          at: CGPoint(x: placement.x + 10, y: tabTop - 8),
                    anchor: .leading)
                var bracket = Path()
                bracket.move(to: CGPoint(x: placement.x + 2, y: tabTop - 16))
                bracket.addLine(to: CGPoint(x: placement.x + 2,
                                            y: tabTop - 12))
                bracket.addLine(to: CGPoint(
                    x: placement.x + placement.width - 2, y: tabTop - 12))
                context.stroke(bracket, with: .color(Theme.accent),
                               lineWidth: 1)
            }

            // Section label + measure number (offset so they never
            // overlap; long section names truncate with ellipsis)
            if let section = measure.sectionName, !section.isEmpty {
                let maxChars = max(4, Int((placement.width - 44) / 7))
                let label = section.count > maxChars
                    ? String(section.prefix(maxChars)) + "…" : section
                drawLabel(context: &context, label, size: 12,
                          weight: .bold, color: Theme.accent,
                          colorKey: "accent",
                          at: CGPoint(x: placement.x + 36,
                                y: systemY + 12),
                    anchor: .leading)
            }
            drawLabel(context: &context, "\(measureIndex + 1)",
                      size: 10, design: .monospaced,
                      color: Theme.measureNumber,
                      colorKey: "measureNumber",
                      at: CGPoint(x: placement.x + 2, y: systemY + 12),
                anchor: .leading)

            // Time signature at system start / on change. It sits
            // in the dedicated zone TabLayout reserves at the
            // measure's left edge (first beat starts after it);
            // x matches the layout's sigExtra calculation, shifted
            // right past a repeat-start sign when present.
            let previous = track.measures[safe: measureIndex - 1]
            let isSystemStart = index.systemStartMeasures
                .contains(measureIndex)
            if isSystemStart
                || previous?.timeSignatureNumerator != measure.timeSignatureNumerator
                || previous?.timeSignatureDenominator != measure.timeSignatureDenominator {
                let signature = "\(measure.timeSignatureNumerator)/\(measure.timeSignatureDenominator)"
                drawLabel(context: &context, signature,
                          size: 11 * min(2.5, max(0.5, layout.stringSpacing / 15)),
                          weight: .bold, design: .serif,
                          color: Theme.secondaryText,
                          colorKey: "secondary",
                          at: CGPoint(x: placement.x
                                    + (measure.repeatStart ? 18 : 6) * min(2.5, max(0.5, layout.stringSpacing / 15)),
                                y: tabTop + CGFloat(stringCount - 1)
                                    * layout.stringSpacing / 2),
                    anchor: .leading)
            }

            // Chord names from the timeline
            if inputs.showChords {
                for event in index.chordEventsByMeasure[measureIndex]
                    ?? [] {
                    if let cursor = layout.cursorPosition(
                        quarter: event.quarter,
                        trackIndex: inputs.trackIndex) {
                        let x = cursor.x
                        let transposed = TabCanvasView
                            .transposeChordName(
                                event.name, by: inputs.transpose
                                    + inputs.capoSimulation,
                                preferFlats: flat)
                        // Collision avoidance: stagger to a second
                        // row when the previous chord name overlaps.
                        let systemIndex = placement.systemIndex
                        var levels = chordLevelRight[systemIndex]
                            ?? [-1e9, -1e9]
                        let nameWidth = CGFloat(transposed.count) * 7.5
                        var level = 0
                        if x < levels[0] + 6, x >= levels[1] + 6 {
                            level = 1
                        }
                        levels[level] = x + nameWidth
                        chordLevelRight[systemIndex] = levels
                        drawLabel(context: &context, transposed,
                                  size: 13, weight: .semibold,
                                  color: Theme.chord,
                                  colorKey: "chord",
                                  at: CGPoint(x: x,
                                        y: systemY + 30
                                            - CGFloat(level) * 15),
                            anchor: .leading)
                    }
                }
            }

            // Beats
            for (voiceIndex, voice) in measure.voices.enumerated() {
                let isPrimary = voiceIndex == measure.primaryVoiceIndex
                var beatX: [CGFloat] = []
                for (beatIndex, beat) in voice.enumerated() {
                    guard let position = index.beatPosition(
                        measureIndex: measureIndex,
                        voiceIndex: voiceIndex,
                        beatIndex: beatIndex) else { continue }
                    beatX.append(position.x)
                    let systemIndex = layout.system(
                        forMeasure: measureIndex)?.index
                    func neighbour(_ measureOffset: Int,
                                   _ beat: Int) -> (Beat, CGFloat)? {
                        let targetMeasure = measureIndex + measureOffset
                        guard let target = track.measures[
                                safe: targetMeasure],
                              target.voices.indices.contains(voiceIndex),
                              target.voices[voiceIndex].indices
                                .contains(beat),
                              layout.system(forMeasure: targetMeasure)?
                                .index == systemIndex,
                              let targetPosition = index.beatPosition(
                                measureIndex: targetMeasure,
                                voiceIndex: voiceIndex,
                                beatIndex: beat)
                        else { return nil }
                        return (target.voices[voiceIndex][beat],
                                CGFloat(targetPosition.x))
                    }
                    let prevBeat = beatIndex > 0
                        ? neighbour(0, beatIndex - 1)?.0
                        : neighbour(-1, (track.measures[
                            safe: measureIndex - 1]?.voices[
                                safe: voiceIndex]?.count ?? 1) - 1)?.0
                    let next = beatIndex + 1 < voice.count
                        ? neighbour(0, beatIndex + 1)
                        : neighbour(1, 0)
                    // Raw next beat ignoring system breaks, so a
                    // tie into the next row still gets a mark.
                    let rawNext: Beat? = beatIndex + 1 < voice.count
                        ? voice[beatIndex + 1]
                        : track.measures[safe: measureIndex + 1]?
                            .voices[safe: voiceIndex]?.first
                    drawBeat(context: &context, beat: beat, track: track,
                             x: position.x, slotWidth: position.width,
                             tabTop: tabTop,
                             staffTop: systemY + (inputs.showChords ? 44 : 26),
                             layout: layout, flat: flat,
                             measureIndex: measureIndex,
                             voiceIndex: voiceIndex, beatIndex: beatIndex,
                             isPrimary: isPrimary,
                             prevBeat: prevBeat,
                             nextBeat: next?.0, nextX: next?.1,
                             rawNextBeat: rawNext)
                }
                // Beam groups for eighth-and-shorter primary beats
                if isPrimary {
                    drawBeams(context: &context, voice: voice, beatX: beatX,
                              stemBaseY: tabBottom + 8)
                }
            }
        }

        // Selection highlight
        if let position = index.beatPosition(
                measureIndex: inputs.selection.measureIndex,
                voiceIndex: inputs.selection.voiceIndex,
                beatIndex: inputs.selection.beatIndex),
           inputs.visibleMeasures.contains(position.measureIndex),
           let system = layout.system(forMeasure: position.measureIndex) {
            let rect = CGRect(x: position.x - 3,
                              y: system.y + layout.staffTopPadding - 6,
                              width: max(18, position.width),
                              height: CGFloat(stringCount - 1)
                                  * layout.stringSpacing + 12)
            context.stroke(Path(roundedRect: rect, cornerRadius: Theme.controlRadius),
                           with: .color(Theme.selection), lineWidth: 1.5)
        }

        // Playback cursor is drawn by CursorOverlayView (60 fps
        // interpolated layer), not here: this static layer must not
        // redraw per frame.

    }

    /// Cached-label draw (see ResolvedTextCache). `colorKey`
    /// must distinguish every distinct color/alpha combination
    /// the caller can pass for the same text/font.
    private func drawLabel(context: inout GraphicsContext,
                           _ text: String, size: CGFloat,
                           weight: Font.Weight = .regular,
                           design: Font.Design = .default,
                           italic: Bool = false,
                           color: Color, colorKey: String,
                           at point: CGPoint,
                           anchor: UnitPoint = .center) {
        ResolvedTextCache.draw(
            context: &context, text: text, size: size,
            weight: weight, design: design, italic: italic,
            color: color, colorKey: colorKey,
            at: point, anchor: anchor)
    }

    private func drawRepeat(context: inout GraphicsContext, x: CGFloat,
                            top: CGFloat, bottom: CGFloat, start: Bool) {
        var path = Path()
        let thinX = start ? x + 4 : x - 4
        path.move(to: CGPoint(x: x, y: top))
        path.addLine(to: CGPoint(x: x, y: bottom))
        context.stroke(path, with: .color(Theme.barLine), lineWidth: 3)
        var thin = Path()
        thin.move(to: CGPoint(x: thinX, y: top))
        thin.addLine(to: CGPoint(x: thinX, y: bottom))
        context.stroke(thin, with: .color(Theme.barLine), lineWidth: 1)
        for fraction in [0.35, 0.65] {
            let cy = top + (bottom - top) * fraction
            let dotX = start ? x + 9 : x - 9
            context.fill(
                Path(ellipseIn: CGRect(x: dotX - 2, y: cy - 2,
                                       width: 4, height: 4)),
                with: .color(Theme.barLine))
        }
    }

    private func drawBeat(context: inout GraphicsContext, beat: Beat,
                          track: Track, x: CGFloat, slotWidth: CGFloat,
                          tabTop: CGFloat,
                          staffTop: CGFloat, layout: TabLayout,
                          flat: Bool, measureIndex: Int, voiceIndex: Int,
                          beatIndex: Int, isPrimary: Bool,
                          prevBeat: Beat?, nextBeat: Beat?,
                          nextX: CGFloat?,
                          rawNextBeat: Beat? = nil) {
        let alpha = isPrimary ? 1.0 : 0.55
        // Note-feedback state for this beat (nil when judging is off).
        let judgeVerdict = feedback.verdict(
            measureIndex: measureIndex, voiceIndex: voiceIndex,
            beatIndex: beatIndex)
        let isNextExpected = feedback.isNextEvent(
            measureIndex: measureIndex, voiceIndex: voiceIndex,
            beatIndex: beatIndex)
        if isNextExpected {
            let rect = CGRect(
                x: x - 3, y: tabTop - 6,
                width: max(18, slotWidth),
                height: CGFloat(track.stringCount - 1)
                    * layout.stringSpacing + 12)
            context.fill(Path(roundedRect: rect, cornerRadius: Theme.controlRadius),
                         with: .color(Theme.playGreen.opacity(0.16)))
            context.stroke(Path(roundedRect: rect, cornerRadius: Theme.controlRadius),
                           with: .color(Theme.playGreen.opacity(0.75)),
                           lineWidth: 1.5)
        }
        // Lyrics / text under the staff
        if let text = beat.text, !text.isEmpty, isPrimary {
            // Long lyrics/annotations truncate instead of colliding
            // with neighbouring syllables.
            let maxChars = max(4, Int(min(220, slotWidth * 3) / 6))
            let label = text.count > maxChars
                ? String(text.prefix(maxChars)) + "…" : text
            drawLabel(context: &context, label, size: 11,
                      color: Theme.lyric.opacity(alpha),
                      colorKey: "lyric\(alpha)",
                      at: CGPoint(x: x, y: tabTop
                    + CGFloat(track.stringCount - 1) * layout.stringSpacing + 28),
                anchor: .leading)
        }
        drawHairpin(context: &context, beat: beat, x: x,
                    slotWidth: slotWidth, tabTop: tabTop,
                    layout: layout, track: track,
                    prevBeat: prevBeat, nextBeat: nextBeat,
                    nextX: nextX, alpha: alpha)
        if inputs.showTechniques {
            drawBeatTechniqueLabels(context: &context, beat: beat, x: x,
                                    tabTop: tabTop, prevBeat: prevBeat,
                                    alpha: alpha)
        }
        if beat.isRest || beat.notes.isEmpty {
            // Rest mark drawn as a zigzag (musical glyphs render as ?).
            let ry = tabTop + CGFloat(track.stringCount - 1)
                * layout.stringSpacing / 2
            var rest = Path()
            rest.move(to: CGPoint(x: x + 2, y: ry - 7))
            rest.addLine(to: CGPoint(x: x + 10, y: ry - 7))
            rest.addLine(to: CGPoint(x: x + 3, y: ry + 1))
            rest.addLine(to: CGPoint(x: x + 10, y: ry + 1))
            rest.addLine(to: CGPoint(x: x + 4, y: ry + 8))
            context.stroke(rest, with: .color(
                Theme.secondaryText.opacity(alpha)), lineWidth: 1.6)
            drawRhythm(context: &context, beat: beat, x: x + 6,
                       stemBaseY: tabTop + CGFloat(track.stringCount - 1)
                           * layout.stringSpacing + 8, alpha: alpha)
            return
        }

        for note in beat.notes {
            let y = tabTop + CGFloat(note.string - 1) * layout.stringSpacing
            let isSelected = measureIndex == inputs.selection.measureIndex
                && voiceIndex == inputs.selection.voiceIndex
                && beatIndex == inputs.selection.beatIndex
                && note.string == inputs.selection.string
            // Fret label, web parity: dead = x, ghost/tie = (n),
            // harmonic = <n> (wrapping the ghost parentheses).
            var label: String
            if note.techniques.contains(.deadNote) || note.fret < 0 {
                label = "x"
            } else {
                label = "\(note.fret)"
                if note.techniques.contains(.ghostNote)
                    || note.techniques.contains(.tie) {
                    label = "(\(label))"
                }
                if note.techniques.contains(.harmonic) {
                    label = "<\(label)>"
                }
            }
            let width = CGFloat(label.count) * 7 + 4
            // Knock out the string line behind the number.
            context.fill(
                Path(CGRect(x: x, y: y - 6, width: width, height: 12)),
                with: .color(Theme.background))
            // Narrow slots (fast runs) shrink the fret font.
            let fretSize: CGFloat = slotWidth < 20 ? 10
                : (slotWidth < 26 ? 11.5 : 13)
            var noteColor = isSelected ? Theme.selection
                : Theme.noteText
            var noteBold = isSelected
            if let judgeVerdict {
                switch judgeVerdict {
                case .correct(_, let matchedStrings, _):
                    noteColor = matchedStrings.contains(note.string)
                        ? Theme.playGreen : Theme.judgeRed
                    noteBold = true
                case .wrong, .missed:
                    noteColor = Theme.judgeRed
                    noteBold = true
                case .pending:
                    if feedback.matchedStrings(
                        measureIndex: measureIndex,
                        voiceIndex: voiceIndex,
                        beatIndex: beatIndex).contains(note.string) {
                        noteColor = Theme.playGreen
                        noteBold = true
                    } else if isNextExpected {
                        noteColor = Theme.playGreen
                        noteBold = true
                    }
                }
            }
            if note.techniques.contains(.ghostNote), !isSelected,
               judgeVerdict == nil || judgeVerdict == .pending {
                noteColor = Theme.secondaryText
            }
            drawLabel(context: &context, label, size: fretSize,
                      weight: noteBold ? .bold : .regular,
                      design: .monospaced,
                      color: noteColor.opacity(alpha),
                      colorKey: "fret\(isSelected)"
                          + "\(String(describing: judgeVerdict))"
                          + "\(note.techniques.contains(.ghostNote))"
                          + "\(alpha)",
                      at: CGPoint(x: x + width / 2, y: y),
                anchor: .center)
            if inputs.showTechniques {
                drawNoteTechniques(context: &context, note: note,
                                   beat: beat, x: x, labelWidth: width,
                                   y: y, slotWidth: slotWidth,
                                   layout: layout, nextBeat: nextBeat,
                                   nextX: nextX,
                                   rawNextBeat: rawNextBeat,
                                   alpha: alpha)
            }
        }

        // Early / late arrow above the beat.
        if let judgeVerdict,
           case .correct(let timing, _, _) = judgeVerdict,
           timing != .onTime {
            drawLabel(context: &context,
                      timing == .early ? "←" : "→", size: 13,
                      weight: .bold, color: Theme.judgeAmber,
                      colorKey: "judgeAmber",
                      at: CGPoint(x: x + 8, y: tabTop - 15),
                      anchor: .center)
        }

        // Staff note heads
        if inputs.showStaff {
            var staffColor: Color? = nil
            if let judgeVerdict {
                switch judgeVerdict {
                case .correct(_, _, let partial):
                    staffColor = partial ? Theme.judgeAmber
                        : Theme.playGreen
                case .wrong, .missed:
                    staffColor = Theme.judgeRed
                case .pending:
                    staffColor = nil
                }
            }
            drawStaffNotes(context: &context, beat: beat, track: track,
                           x: x + 7, staffTop: staffTop, flat: flat,
                           alpha: alpha, judgeColor: staffColor)
        }

        if isPrimary {
            drawRhythm(context: &context, beat: beat, x: x + 6,
                       stemBaseY: tabTop + CGFloat(track.stringCount - 1)
                           * layout.stringSpacing + 8, alpha: alpha)
            if beat.tupletNotes > 0 {
                drawLabel(context: &context,
                          "\(beat.tupletNotes)", size: 10,
                          weight: .bold,
                          color: Theme.secondaryText,
                          colorKey: "secondary",
                          at: CGPoint(x: x + 6, y: tabTop - 10),
                          anchor: .center)
            }
        }
    }

    /// Crescendo/decrescendo wedge under the tab (below rhythm
    /// stems and lyrics; TabLayout reserves the lane). GPIF marks
    /// every beat under the hairpin, so each beat draws one segment
    /// whose opening height grows/shrinks across the run; segments
    /// meet at the next beat, and a run ending at a system break
    /// closes at the slot edge.
    private func drawHairpin(context: inout GraphicsContext, beat: Beat,
                             x: CGFloat, slotWidth: CGFloat,
                             tabTop: CGFloat, layout: TabLayout,
                             track: Track, prevBeat: Beat?,
                             nextBeat: Beat?, nextX: CGFloat?,
                             alpha: Double) {
        guard let hairpin = beat.hairpin else { return }
        let tabBottom = tabTop + CGFloat(track.stringCount - 1)
            * layout.stringSpacing
        let centerY = tabBottom + 40
        let startX = x + 6
        let continues = nextBeat?.hairpin == hairpin && nextX != nil
        let endX = continues ? (nextX ?? x) + 6
            : x + max(slotWidth, 20)
        guard endX > startX + 4 else { return }
        let startedBefore = prevBeat?.hairpin == hairpin
        // Half-heights at segment ends; a lone beat gets the full
        // wedge, run segments interpolate between neighbours.
        let openStart: CGFloat = startedBefore ? 3 : 0.5
        let openEnd: CGFloat = continues ? 4.5 : 6
        let (h0, h1) = hairpin == .crescendo
            ? (openStart, openEnd) : (openEnd, openStart)
        var path = Path()
        path.move(to: CGPoint(x: startX, y: centerY - h0))
        path.addLine(to: CGPoint(x: endX, y: centerY - h1))
        path.move(to: CGPoint(x: startX, y: centerY + h0))
        path.addLine(to: CGPoint(x: endX, y: centerY + h1))
        context.stroke(path,
                       with: .color(Theme.secondaryText.opacity(alpha)),
                       lineWidth: 1.1)
    }

    /// Beat-level run labels above the top string: P.M. (palm
    /// mute / 制音), let ring (延音), fade in (渐强). Only the
    /// first beat of a consecutive run is labelled (web parity),
    /// so a long muted passage does not repeat the text into its
    /// neighbours; the label repeats after a system break because
    /// the caller passes no previous beat across systems.
    private func drawBeatTechniqueLabels(
        context: inout GraphicsContext, beat: Beat, x: CGFloat,
        tabTop: CGFloat, prevBeat: Beat?, alpha: Double) {
        func runStart(_ technique: Technique) -> Bool {
            beat.notes.contains { $0.techniques.contains(technique) }
                && !(prevBeat?.notes.contains {
                    $0.techniques.contains(technique)
                } ?? false)
        }
        var labels: [String] = []
        if runStart(.palmMute) { labels.append("P.M.") }
        if runStart(.letRing) { labels.append("let ring") }
        if runStart(.fadeIn) { labels.append("fade in") }
        guard !labels.isEmpty else { return }
        // Tuplet numbers sit at x + 6 on the same lane; shift past.
        let labelX = x + (beat.tupletNotes > 0 ? 16 : 0)
        drawLabel(context: &context,
                  labels.joined(separator: " · "), size: 10,
                  weight: .semibold,
                  color: Theme.secondaryText.opacity(alpha),
                  colorKey: "secondary\(alpha)",
                  at: CGPoint(x: labelX, y: tabTop - 14),
            anchor: .leading)
    }

    /// Per-note technique marks, in collision-avoiding lanes:
    /// articulations (staccato •, accent >, heavy accent ^) and the
    /// vibrato wave above the fret number — shifted right when the
    /// string above carries a note in the same chord — the bend
    /// arrow + amount to the right of the number, and slide /
    /// hammer-on / pull-off / tie connectors to the next
    /// same-string note (falling back to /, h, p, ⌒ when that note
    /// is on another system or missing).
    private func drawNoteTechniques(
        context: inout GraphicsContext, note: Note, beat: Beat,
        x: CGFloat, labelWidth: CGFloat, y: CGFloat,
        slotWidth: CGFloat, layout: TabLayout,
        nextBeat: Beat?, nextX: CGFloat?,
        rawNextBeat: Beat? = nil, alpha: Double) {
        let techniques = note.techniques
        let occupiedAbove = beat.notes.contains {
            $0.string == note.string - 1
        }
        let centerX = x + labelWidth / 2
        let markY = y - 11
        var laneX = occupiedAbove ? x + labelWidth + 4 : centerX
        let laneAnchor: UnitPoint = occupiedAbove ? .leading : .center

        var articulations = ""
        if techniques.contains(.staccato) { articulations += "•" }
        if techniques.contains(.heavyAccent) {
            articulations += "^"
        } else if techniques.contains(.accentuated) {
            articulations += ">"
        }
        if !articulations.isEmpty {
            drawLabel(context: &context, articulations, size: 11,
                      weight: .bold,
                      color: Theme.noteText.opacity(alpha),
                      colorKey: "noteText\(alpha)",
                      at: CGPoint(x: laneX, y: markY),
                      anchor: laneAnchor)
            laneX += occupiedAbove ? 12 : 14
        }

        if techniques.contains(.vibrato) {
            // Wave glyph drawn as a path: 〜 renders inconsistently
            // across fonts and can come out as a missing-glyph box.
            let waveWidth: CGFloat = 14
            let waveX = occupiedAbove || !articulations.isEmpty
                ? laneX : centerX - waveWidth / 2
            var wave = Path()
            let steps = 16
            for step in 0...steps {
                let fraction = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(
                    x: waveX + waveWidth * fraction,
                    y: markY + sin(fraction * .pi * 2) * 2.2)
                if step == 0 { wave.move(to: point) }
                else { wave.addLine(to: point) }
            }
            context.stroke(wave,
                           with: .color(Theme.accent.opacity(alpha)),
                           lineWidth: 1.3)
        }

        if techniques.contains(.bend) {
            let amount = note.bendSemitones > 0 ? note.bendSemitones : 1
            let amountText = amount >= 2 ? "full"
                : amount >= 1.5 ? "1½"
                : amount >= 1 ? "1"
                : amount >= 0.5 ? "½" : "¼"
            let arrowX = x + labelWidth + 3
            let arrowTop = y - min(17, layout.stringSpacing * 1.15)
            var arrow = Path()
            arrow.move(to: CGPoint(x: arrowX, y: y - 2))
            arrow.addLine(to: CGPoint(x: arrowX, y: arrowTop))
            arrow.move(to: CGPoint(x: arrowX - 3, y: arrowTop + 5))
            arrow.addLine(to: CGPoint(x: arrowX, y: arrowTop))
            arrow.addLine(to: CGPoint(x: arrowX + 3, y: arrowTop + 5))
            context.stroke(arrow,
                           with: .color(Theme.accent.opacity(alpha)),
                           lineWidth: 1.4)
            let textWidth = CGFloat(amountText.count) * 6 + 4
            context.fill(
                Path(CGRect(x: arrowX + 4, y: y - 15,
                            width: textWidth, height: 12)),
                with: .color(Theme.background))
            drawLabel(context: &context, amountText, size: 9.5,
                      design: .monospaced,
                      color: Theme.accent.opacity(alpha),
                      colorKey: "accent\(alpha)",
                      at: CGPoint(x: arrowX + 6, y: y - 9),
                anchor: .leading)
        }

        let nextNote = nextBeat?.notes.first { $0.string == note.string }
        // Tie marking lives on the destination note (GP type 2 /
        // GPIF destination="true", alphaTab isTieDestination), so
        // the arc is drawn from the origin: this note connects
        // forward only when the next same-string note is a tie
        // destination. Drawing from a destination note (the old
        // behaviour) put the arc after (n) instead of into it.
        let rawNextNote = rawNextBeat?.notes.first {
            $0.string == note.string
        }
        // No fret equality requirement: some files store a
        // placeholder fret on the destination (alphaTab inherits
        // pitch from the origin), the tie link still exists.
        let isTieOrigin = (nextNote ?? rawNextNote)?
            .techniques.contains(.tie) == true
        let wantsConnector = techniques.contains(.slide)
            || techniques.contains(.hammerOn)
            || techniques.contains(.pullOff)
            || isTieOrigin
        guard wantsConnector else { return }
        let startX = x + labelWidth + (techniques.contains(.bend)
                                       ? 16 : 2)
        if let nextX, let nextNote, nextX - 2 > startX + 4 {
            let endX = nextX - 2
            if techniques.contains(.slide) {
                var line = Path()
                line.move(to: CGPoint(x: startX, y: y))
                line.addLine(to: CGPoint(x: endX, y: y))
                context.stroke(
                    line,
                    with: .color(Theme.secondaryText.opacity(alpha)),
                    lineWidth: 1.2)
            } else {
                // Hammer/pull/tie slur arc, height capped so long
                // ties stay a shallow arc (web parity).
                let distance = endX - startX
                let arcHeight = min(20, max(7, distance * 0.28))
                var arc = Path()
                arc.move(to: CGPoint(x: startX, y: y - 4))
                arc.addQuadCurve(
                    to: CGPoint(x: endX, y: y - 4),
                    control: CGPoint(x: (startX + endX) / 2,
                                     y: y - 4 - arcHeight * 2))
                context.stroke(
                    arc,
                    with: .color(Theme.secondaryText.opacity(alpha)),
                    lineWidth: 1.2)
                if techniques.contains(.hammerOn)
                    || techniques.contains(.pullOff) {
                    // GP binary/GPIF Hopo marks the origin only;
                    // direction follows the pitch change.
                    let isPull = techniques.contains(.pullOff)
                        || nextNote.fret < note.fret
                    drawLabel(context: &context,
                              isPull ? "p" : "h", size: 11,
                              design: .serif, italic: true,
                              color: Theme.secondaryText
                                  .opacity(alpha),
                              colorKey: "secondary\(alpha)",
                              at: CGPoint(x: (startX + endX) / 2,
                                    y: y - 8 - arcHeight),
                        anchor: .center)
                }
            }
        } else {
            // No visible destination: keep a compact fallback mark
            // so the technique never silently disappears.
            let fallback: String
            if techniques.contains(.slide) {
                fallback = "/"
            } else if techniques.contains(.pullOff) {
                fallback = "p"
            } else if techniques.contains(.hammerOn) {
                fallback = "h"
            } else {
                fallback = "⌒"
            }
            let fallbackX = occupiedAbove || !articulations.isEmpty
                || techniques.contains(.vibrato)
                ? x + labelWidth + 4 : centerX
            drawLabel(context: &context, fallback, size: 11,
                      weight: .semibold, design: .serif,
                      italic: true,
                      color: Theme.accent.opacity(alpha),
                      colorKey: "accent\(alpha)",
                      at: CGPoint(x: fallbackX, y: markY),
                anchor: fallbackX == centerX ? .center : .leading)
        }
    }

    private func drawRhythm(context: inout GraphicsContext, beat: Beat,
                            x: CGFloat, stemBaseY: CGFloat, alpha: Double) {
        let stemHeight: CGFloat = 18
        var stem = Path()
        stem.move(to: CGPoint(x: x, y: stemBaseY))
        stem.addLine(to: CGPoint(x: x, y: stemBaseY + stemHeight))
        context.stroke(stem,
                       with: .color(Theme.rhythm.opacity(alpha)),
                       lineWidth: 1.2)
        let flags: Int
        switch beat.duration {
        case .whole, .half, .quarter: flags = 0
        case .eighth: flags = 1
        case .sixteenth: flags = 2
        case .thirtySecond: flags = 3
        case .sixtyFourth: flags = 4
        }
        for flag in 0..<flags {
            var path = Path()
            let y = stemBaseY + stemHeight - CGFloat(flag) * 5
            path.move(to: CGPoint(x: x, y: y))
            path.addQuadCurve(to: CGPoint(x: x + 7, y: y - 4),
                              control: CGPoint(x: x + 6, y: y - 1))
            context.stroke(path,
                           with: .color(Theme.rhythm.opacity(alpha)),
                           lineWidth: 1.2)
        }
        for dot in 0..<beat.dots {
            context.fill(
                Path(ellipseIn: CGRect(x: x + 5 + CGFloat(dot) * 6,
                                       y: stemBaseY + 2,
                                       width: 3.5, height: 3.5)),
                with: .color(Theme.rhythm.opacity(alpha)))
        }
    }

    private func drawBeams(context: inout GraphicsContext, voice: [Beat],
                           beatX: [CGFloat], stemBaseY: CGFloat) {
        var groupStart: Int? = nil
        func flush(upTo end: Int) {
            guard let start = groupStart, end - start >= 2,
                  beatX.indices.contains(start),
                  beatX.indices.contains(end - 1) else {
                groupStart = nil
                return
            }
            let y = stemBaseY + 18
            var path = Path()
            path.move(to: CGPoint(x: beatX[start] + 6, y: y))
            path.addLine(to: CGPoint(x: beatX[end - 1] + 6, y: y))
            context.stroke(path, with: .color(Theme.rhythm), lineWidth: 3)
            groupStart = nil
        }
        for (index, beat) in voice.enumerated() {
            let beamable = beat.duration == .eighth
                || beat.duration == .sixteenth
                || beat.duration == .thirtySecond
            if beamable {
                if groupStart == nil { groupStart = index }
            } else {
                flush(upTo: index)
            }
        }
        flush(upTo: voice.count)
    }

    /// Simple staff: note heads on diatonic positions with accidentals
    /// relative to the key signature; bass clef for low tracks.
    private func drawStaffNotes(context: inout GraphicsContext,
                                beat: Beat, track: Track, x: CGFloat,
                                staffTop: CGFloat, flat: Bool,
                                alpha: Double,
                                judgeColor: Color? = nil) {
        // Bass clef for bass instruments; the tuning test only
        // applies to fretted tracks (a piano track carries the
        // default guitar tuning and must not read as bass).
        let isBass = (32...39).contains(track.midiProgram)
            || (track.fretted && (track.tuning.max() ?? 64) < 50)
        // Reference: treble bottom line E4 (64), bass top line A3 (57).
        // Diatonic position comes from the key-aware spelling,
        // so Eb sits on the E line and E# in F# major too.
        let keySignature = keySignature
        func diatonic(_ pitch: Int) -> Int {
            let spelled = PitchName.spelling(
                pitch: pitch, keySignature: keySignature)
            let stepIndex = ["C", "D", "E", "F", "G", "A", "B"]
                .firstIndex(of: spelled.step) ?? 0
            return spelled.octave * 7 + stepIndex
        }
        let reference = isBass ? diatonic(57) : diatonic(64)
        let referenceY = isBass ? staffTop : staffTop + 28
        // Letters the key signature alters (for natural signs).
        let sharpLetters = ["F", "C", "G", "D", "A", "E", "B"]
        let flatLetters = ["B", "E", "A", "D", "G", "C", "F"]
        func keyAlter(forStep step: String) -> Int {
            if keySignature > 0,
               sharpLetters.prefix(keySignature).contains(step) {
                return 1
            }
            if keySignature < 0,
               flatLetters.prefix(-keySignature).contains(step) {
                return -1
            }
            return 0
        }

        for note in beat.notes where !note.techniques.contains(.deadNote) {
            // Written pitch: explicitPitch for piano/drum/voice
            // staves (the old code derived every such note from
            // string/fret and drew them all as E4); capo
            // simulation applies to fretted tracks only.
            guard let written = track.pitch(for: note) else { continue }
            let pitch = written + inputs.transpose
                + (track.fretted ? inputs.capoSimulation : 0)
            let steps = diatonic(pitch) - reference
            let y = referenceY - CGFloat(steps) * 3.5
            // Ledger lines
            var ledgerY = staffTop - 7
            while ledgerY >= y - 1 {
                var path = Path()
                path.move(to: CGPoint(x: x - 8, y: ledgerY))
                path.addLine(to: CGPoint(x: x + 8, y: ledgerY))
                context.stroke(path, with: .color(Theme.staffLine),
                               lineWidth: 0.8)
                ledgerY -= 7
            }
            ledgerY = staffTop + 35
            while ledgerY <= y + 1 {
                var path = Path()
                path.move(to: CGPoint(x: x - 8, y: ledgerY))
                path.addLine(to: CGPoint(x: x + 8, y: ledgerY))
                context.stroke(path, with: .color(Theme.staffLine),
                               lineWidth: 0.8)
                ledgerY += 7
            }
            let spelled = PitchName.spelling(
                pitch: pitch, keySignature: keySignature)
            let accidental: String? = spelled.alter
                != keyAlter(forStep: spelled.step)
                ? (spelled.alter > 0 ? "♯"
                   : spelled.alter < 0 ? "♭" : "♮")
                : nil
            if let accidental {
                drawLabel(context: &context, accidental, size: 12,
                          color: Theme.noteText.opacity(alpha),
                          colorKey: "noteText\(alpha)",
                          at: CGPoint(x: x - 9, y: y),
                          anchor: .center)
            }
            let filled = beat.duration != .whole && beat.duration != .half
            let head = Path(ellipseIn: CGRect(x: x - 4.5, y: y - 3.2,
                                              width: 9, height: 6.4))
            let headColor = (judgeColor ?? Theme.noteText).opacity(alpha)
            if filled {
                context.fill(head, with: .color(headColor))
            } else {
                context.stroke(head, with: .color(headColor),
                               lineWidth: 1.2)
            }
        }
    }
}

/// 60 fps playback cursor layer. A `TimelineView` animation clock
/// interpolates the position from the audio clock every frame, so
/// the line glides continuously instead of stepping at the coarse
/// publish rate; only this tiny layer redraws. Paused (single
/// static frame) when not playing.
struct CursorOverlayView: View {
    @ObservedObject var store: DocumentStore
    @ObservedObject var playback: PlaybackController
    var layout: TabLayout
    var stringCount: Int

    var body: some View {
        // The layer is only as big as the cursor shape itself,
        // positioned by offset from the score's top-leading
        // corner (the parent ZStack alignment). It used to be
        // framed at the full score size (contentWidth x
        // contentHeight -- thousands of points tall on a long
        // song), so every 60 fps cursor move updated a
        // document-sized layer in the display list.
        TimelineView(.animation(minimumInterval: 1.0 / 60.0,
                                paused: !playback.isPlaying)) { timeline in
            let quarter = playback.isPlaying
                ? playback.interpolatedQuarter(at: timeline.date)
                : playback.currentQuarter
            if playback.isPlaying || quarter > 0 {
                cursorShape(quarter: quarter)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func cursorShape(quarter: Double) -> some View {
        switch store.cursorMode {
        case .beatLine:
            if let cursor = layout.cursorPosition(
                    quarter: quarter,
                    trackIndex: store.selectedTrackIndex) {
                let top = cursor.system.y + (store.showChords ? 22 : 16)
                let height = layout.staffTopPadding
                    + CGFloat(stringCount - 1) * layout.stringSpacing
                    + 14 - (store.showChords ? 22 : 16)
                Rectangle()
                    .fill(Theme.cursor)
                    .frame(width: 2, height: max(1, height))
                    .offset(x: cursor.x - 1, y: top)
            }
        case .measureHighlight:
            let measureIndex = store.measureIndex(atQuarter: quarter)
            if let placement = layout.measurePlacement(forMeasure: measureIndex),
               let system = layout.system(forMeasure: measureIndex) {
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Theme.playGreen.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.controlRadius)
                            .stroke(Theme.playGreen.opacity(0.7),
                                    lineWidth: 1.5))
                    .frame(width: placement.width,
                           height: CGFloat(stringCount - 1)
                               * layout.stringSpacing + 12)
                    .offset(x: placement.x,
                            y: system.y + layout.staffTopPadding - 6)
            }
        case .scrollOnly:
            EmptyView()
        }
    }
}

/// Reports the enclosing platform scroll view's content offset.
/// Placed in the scroll content's background so the scroll view is
/// an ancestor. This is the primary offset source for tile
/// culling: unlike SwiftUI geometry/preference delivery, AppKit/
/// UIKit report every scroll movement, including the compositor-
/// only translation of a macOS document view and programmatic
/// `scrollTo` animations. (`onScrollGeometryChange` would be the
/// SwiftUI-native route but needs macOS 15 / iOS 18; deployment
/// targets here are macOS 13 / iOS 16.)
#if os(macOS)
private typealias ScrollOffsetObserver = ScrollOffsetObserverMac
private struct ScrollOffsetObserverMac: NSViewRepresentable {
    var onOffset: (CGPoint) -> Void
    var onUserScroll: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOffset: onOffset, onUserScroll: onUserScroll)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    static func dismantleNSView(_ nsView: NSView,
                                coordinator: Coordinator) {
        // CADisplayLink retains its target; without this the
        // perf driver (and coordinator) would tick forever
        // after the canvas is recreated.
        coordinator.stopPerfDriver()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onOffset = onOffset
        context.coordinator.onUserScroll = onUserScroll
        // Re-find only when the enclosing scroll view actually
        // changed (toggling scroll axes can replace it under a
        // surviving observer view). This runs on every canvas
        // body pass -- 15 Hz playback, ~33/s while scrolling --
        // and used to enqueue an async ancestor walk each time.
        if nsView.enclosingScrollView?.contentView
            !== context.coordinator.clipView {
            context.coordinator.attach(to: nsView)
        }
    }

    final class Coordinator {
        var onOffset: (CGPoint) -> Void
        var onUserScroll: () -> Void
        private(set) weak var clipView: NSClipView?
        private weak var scrollView: NSScrollView?
        private var token: NSObjectProtocol?
        private var liveToken: NSObjectProtocol?
        // PerfProbe driver state (only used when probe enabled).
        private var displayLink: NSObject?
        private var driverStart = 0.0
        private var lastTick = 0.0
        private var driverAnnounced = false

        init(onOffset: @escaping (CGPoint) -> Void,
             onUserScroll: @escaping () -> Void) {
            self.onOffset = onOffset
            self.onUserScroll = onUserScroll
        }

        deinit {
            if let token {
                NotificationCenter.default.removeObserver(token)
            }
            if let liveToken {
                NotificationCenter.default.removeObserver(liveToken)
            }
            if #available(macOS 14.0, *) {
                (displayLink as? CADisplayLink)?.invalidate()
            }
        }

        /// PerfProbe: display-link frame sampling + deterministic
        /// auto-scroll (4 s down/up at 900 pt/s, then 2700 pt/s,
        /// repeating) so scroll cost is measurable without GUI
        /// input synthesis, which cannot reproduce trackpad
        /// scrolling. Starts 2.5 s after attach.
        private func startPerfDriver(on view: NSView) {
            guard PerfProbe.enabled, displayLink == nil,
                  #available(macOS 14.0, *) else { return }
            driverStart = CFAbsoluteTimeGetCurrent() + 2.5
            let link = view.displayLink(
                target: self, selector: #selector(perfTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func stopPerfDriver() {
            if #available(macOS 14.0, *) {
                (displayLink as? CADisplayLink)?.invalidate()
            }
            displayLink = nil
        }

        @available(macOS 14.0, *)
        @objc private func perfTick(_ link: CADisplayLink) {
            let now = CFAbsoluteTimeGetCurrent()
            PerfProbe.frameTick(at: now)
            defer { lastTick = now }
            guard now >= driverStart, lastTick > 0,
                  let clip = clipView, let scrollView
            else { return }
            if !driverAnnounced {
                driverAnnounced = true
                // Like a manual scroll: disengage follow.
                onUserScroll()
                PerfProbe.log("=== auto-scroll driver start ===")
            }
            let phase = (now - driverStart)
                .truncatingRemainder(dividingBy: 16)
            let speed: Double
            switch phase {
            case ..<4: speed = 900
            case ..<8: speed = -900
            case ..<12: speed = 2700
            default: speed = -2700
            }
            let dt = min(0.05, now - lastTick)
            let docHeight = scrollView.documentView?.frame.height
                ?? clip.bounds.height
            let maxY = max(0, docHeight - clip.bounds.height)
            let newY = min(maxY, max(0,
                clip.bounds.origin.y + speed * dt))
            clip.scroll(to: NSPoint(
                x: clip.bounds.origin.x, y: newY))
            scrollView.reflectScrolledClipView(clip)
        }

        func attach(to view: NSView, attempt: Int = 0) {
            // The view is not in the hierarchy yet during make;
            // deferring also keeps the initial report (a state
            // write) out of the view-update pass.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                var ancestor = view.superview
                while let current = ancestor {
                    if let scrollView = current as? NSScrollView {
                        self.observe(scrollView, hostView: view)
                        return
                    }
                    ancestor = current.superview
                }
                // Not in the hierarchy yet (or the scroll view was
                // just replaced): retry briefly instead of silently
                // falling back to the preference probe alone.
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.05) { [weak self, weak view] in
                        guard let self, let view else { return }
                        self.attach(to: view, attempt: attempt + 1)
                    }
                }
            }
        }

        private func observe(_ scrollView: NSScrollView,
                             hostView: NSView) {
            self.scrollView = scrollView
            startPerfDriver(on: hostView)
            let clip = scrollView.contentView
            guard clipView !== clip else {
                onOffset(clip.bounds.origin)
                return
            }
            if let token {
                NotificationCenter.default.removeObserver(token)
            }
            if let liveToken {
                NotificationCenter.default.removeObserver(liveToken)
            }
            clipView = clip
            // Live-scroll notifications fire only for user-driven
            // scrolling (wheel/trackpad/scroller), never for
            // programmatic scrollTo, so follow scrolling cannot
            // disengage itself.
            liveToken = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView, queue: .main) { [weak self] _ in
                self?.onUserScroll()
            }
            clip.postsBoundsChangedNotifications = true
            token = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clip, queue: .main) { [weak self] _ in
                guard let self, let clip = self.clipView else { return }
                // SwiftUI's macOS document view is flipped, so the
                // clip bounds origin is the content offset.
                self.onOffset(clip.bounds.origin)
            }
            onOffset(clip.bounds.origin)
        }
    }
}
#elseif os(iOS)
private typealias ScrollOffsetObserver = ScrollOffsetObserverIOS
private struct ScrollOffsetObserverIOS: UIViewRepresentable {
    var onOffset: (CGPoint) -> Void
    var onUserScroll: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOffset: onOffset, onUserScroll: onUserScroll)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onOffset = onOffset
        context.coordinator.onUserScroll = onUserScroll
        // Same guard as macOS: only re-attach when the enclosing
        // scroll view changed, not on every body pass.
        var ancestor = uiView.superview
        var enclosing: UIScrollView?
        while let current = ancestor {
            if let scroll = current as? UIScrollView {
                enclosing = scroll
                break
            }
            ancestor = current.superview
        }
        if enclosing !== context.coordinator.scrollView {
            context.coordinator.attach(to: uiView)
        }
    }

    final class Coordinator {
        var onOffset: (CGPoint) -> Void
        var onUserScroll: () -> Void
        private(set) weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var panObservation: NSKeyValueObservation?

        init(onOffset: @escaping (CGPoint) -> Void,
             onUserScroll: @escaping () -> Void) {
            self.onOffset = onOffset
            self.onUserScroll = onUserScroll
        }

        func attach(to view: UIView, attempt: Int = 0) {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                var ancestor = view.superview
                while let current = ancestor {
                    if let scroll = current as? UIScrollView {
                        self.observe(scroll)
                        return
                    }
                    ancestor = current.superview
                }
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.05) { [weak self, weak view] in
                        guard let self, let view else { return }
                        self.attach(to: view, attempt: attempt + 1)
                    }
                }
            }
        }

        private func observe(_ scroll: UIScrollView) {
            guard scrollView !== scroll else {
                report(scroll)
                return
            }
            scrollView = scroll
            // User drag only (programmatic scrollTo does not move
            // the pan recognizer), mirroring macOS live scroll.
            panObservation = scroll.panGestureRecognizer.observe(
                \.state, options: [.new]) { [weak self] _, change in
                if change.newValue == .began {
                    self?.onUserScroll()
                }
            }
            observation = scroll.observe(
                \.contentOffset, options: [.new]) { [weak self] scroll, _ in
                self?.report(scroll)
            }
            report(scroll)
        }

        private func report(_ scroll: UIScrollView) {
            onOffset(CGPoint(
                x: scroll.contentOffset.x
                    + scroll.adjustedContentInset.left,
                y: scroll.contentOffset.y
                    + scroll.adjustedContentInset.top))
        }
    }
}
#endif

/// Lookup indexes over a layout, built once per layout instead of
/// linear scans inside the draw loop (the old draw did
/// `layout.beats.first(where:)` per beat — O(beats^2) — and scanned
/// the whole chord timeline per measure).
struct TabLayoutIndex {
    var beatByKey: [Int: TabLayout.BeatPosition] = [:]
    var chordEventsByMeasure: [Int: [ChordEvent]] = [:]
    var systemStartMeasures: Set<Int> = []

    func beatPosition(measureIndex: Int, voiceIndex: Int,
                      beatIndex: Int) -> TabLayout.BeatPosition? {
        beatByKey[(measureIndex << 20) | (voiceIndex << 16) | beatIndex]
    }
}

/// Caches the tab layout + indexes; recomputes only when the score
/// revision, track, width bucket, zoom or display options change.
/// (Layout used to be recomputed on every view-body evaluation,
/// i.e. 30x/s during playback.)
@MainActor
final class TabLayoutBox {
    private(set) var key = ""
    private(set) var cachedContentWidth: Double = 0
    private var cachedLayout: TabLayout?
    private var cachedIndex = TabLayoutIndex()

    func resolve(store: DocumentStore, availableWidth: Double)
        -> (layout: TabLayout, index: TabLayoutIndex) {
        let widthBucket = Int(max(320, availableWidth) / 8) * 8
        let newKey = "\(store.scoreRevision)|\(store.selectedTrackIndex)"
            + "|\(widthBucket)|\(store.zoom)|\(store.showChords)"
            + "|\(store.showStaff)|\(store.horizontalScroll)"
            + "|\(store.measuresPerRow)"
        if newKey == key, let cachedLayout {
            return (cachedLayout, cachedIndex)
        }
        let layout = TabLayoutEngine.layout(
            score: store.score,
            trackIndex: store.selectedTrackIndex,
            availableWidth: store.horizontalScroll
                ? 100000 : Double(widthBucket),
            zoom: store.zoom, showChords: store.showChords,
            showStaff: store.showStaff,
            measuresPerRow: store.measuresPerRow)
        var index = TabLayoutIndex()
        for beat in layout.beats {
            index.beatByKey[(beat.measureIndex << 20)
                | (beat.voiceIndex << 16) | beat.beatIndex] = beat
        }
        index.systemStartMeasures = Set(layout.systems.map(\.firstMeasure))
        // Group chord events by measure once (binary search over the
        // cached measure starts per event, not a scan per measure).
        let starts = store.measureStarts
        for event in store.chordTimeline {
            var low = 0
            var high = starts.count - 1
            var measure = 0
            while low <= high {
                let mid = (low + high) / 2
                if starts[mid] <= event.quarter {
                    measure = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            index.chordEventsByMeasure[measure, default: []].append(event)
        }
        key = newKey
        cachedContentWidth = layout.contentWidth
        cachedLayout = layout
        cachedIndex = index
        return (layout, index)
    }
}

/// Logic-style dark chrome: layered neutral grays (#1e1e1e / #2c2c2c /
/// #3a3a3a), hairline dividers, small radii, and exactly two accent
/// colors — play green and selection orange. Everything else stays gray;
/// chord/lyric labels use a desaturated warm gray only to remain
/// distinguishable from note text.
enum Theme {
    // Layered grays
    static let background = Color(red: 0.118, green: 0.118, blue: 0.118) // #1e1e1e
    static let panel = Color(red: 0.173, green: 0.173, blue: 0.173)      // #2c2c2c
    static let panelAlt = Color(red: 0.227, green: 0.227, blue: 0.227)   // #3a3a3a
    static let controlBar = Color(red: 0.141, green: 0.141, blue: 0.141) // #242424
    static let hairline = Color.white.opacity(0.09)
    // Panel geometry tokens — one set for every panel junction
    // (inspector / tone / fingering / bottom panel / track list) so
    // borders, radii and spacing line up instead of each panel
    // inventing its own. Layering rule (Logic-style dark grays):
    //   background #1e1e1e  score / window base
    //   controlBar #242424  chrome containers (inspector, bottom
    //                       panel, track list, headers, strips)
    //   panel      #2c2c2c  cards inside a container (tone sections,
    //                       inspector summary, mixer strips,
    //                       fingering strip)
    //   inset      #242424  wells inside a card (fretboard board,
    //                       chord box) with hairline + panelRadius
    // Adjacent full-bleed strips are separated by exactly one
    // hairline; cards inside a container use panelSpacing gaps and
    // no extra dividers (no double borders).
    static let panelRadius: CGFloat = 6
    static let controlRadius: CGFloat = 4
    static let smallRadius: CGFloat = 3
    static let microRadius: CGFloat = 2
    static let overlayRadius: CGFloat = 8
    static let panelPadding: CGFloat = 10
    static let panelSpacing: CGFloat = 10
    static let stripPaddingH: CGFloat = 12
    static let stripPaddingV: CGFloat = 6
    static let inset = controlBar
    static let text = Color(red: 0.91, green: 0.91, blue: 0.91)
    // 0.68 gray: 5.1:1 on panelAlt (lightest chrome), 6.2:1 on
    // panel — clears WCAG AA 4.5:1 everywhere it is used.
    // Never stack .opacity on it for text; use disabledText.
    static let secondaryText = Color(red: 0.68, green: 0.68, blue: 0.68)
    /// Solid dim gray for disabled glyphs (opacity stacking on
    /// secondaryText fell to ~3:1); still clearly dimmer than
    /// secondaryText while staying legible.
    static let disabledText = Color(red: 0.50, green: 0.50, blue: 0.50)
    /// Text/icon color ON the saturated accents (orange, green,
    /// amber, mute red): black is 6.4-10:1 there, white was
    /// 2.1-2.4:1. Every filled-accent control uses this.
    static let onAccent = Color.black
    /// Logic-convention M/S fills, defined once (were hardcoded
    /// in both the track list and the mixer, slightly apart).
    static let muteRed = Color(red: 0.92, green: 0.38, blue: 0.34)
    static let soloAmber = Color(red: 0.85, green: 0.62, blue: 0.18)
    static let warningAmber = Color(red: 0.85, green: 0.62, blue: 0.25)
    static let dirtyYellow = Color(red: 0.92, green: 0.78, blue: 0.25)
    static let tooltipBackground = Color(red: 0.07, green: 0.07,
                                         blue: 0.07)
    static let tooltipBorder = Color.white.opacity(0.32)
    static let peakLine = Color.white.opacity(0.9)
    static let faderFill = Color(red: 0.52, green: 0.52, blue: 0.52)
    static let tunerOrange = Color(red: 0.92, green: 0.48, blue: 0.20)
    static let pianoWhiteKey = Color(red: 0.88, green: 0.88, blue: 0.86)
    static let pianoBlackKey = Color.black
    // Semantic type hierarchy (one token per role instead of
    // caption everywhere); all follow the interface font scale.
    static let panelTitle = Font.subheadline.bold()
    static let sectionHeader = Font.caption.bold()
    static let controlLabel = Font.callout
    static let controlLabelSmall = Font.caption
    static let metadata = Font.caption2
    static let hint = Font.footnote
    // The only two accents
    static let playGreen = Color(red: 0.20, green: 0.78, blue: 0.35)
    static let accentOrange = Color(red: 1.0, green: 0.55, blue: 0.10)  // orange accent on gray
    static let accent = accentOrange
    static let selection = Color(red: 1.0, green: 0.62, blue: 0.20)
    // LCD display
    static let lcdBackground = Color(red: 0.055, green: 0.065, blue: 0.055)
    static let lcdText = Color(red: 0.84, green: 0.90, blue: 0.82)
    static let lcdLabel = Color(red: 0.58, green: 0.66, blue: 0.58) // 7.5:1 on lcdBackground
    // Score canvas
    static let chord = Color(red: 0.82, green: 0.76, blue: 0.62)
    static let noteText = Color(red: 0.93, green: 0.93, blue: 0.91)
    static let tabLine = Color(red: 0.52, green: 0.52, blue: 0.52) // 4.5:1 on background
    static let staffLine = Color(red: 0.44, green: 0.44, blue: 0.44) // 3.4:1 on background
    static let barLine = Color(red: 0.52, green: 0.52, blue: 0.52)
    static let measureNumber = Color(red: 0.68, green: 0.68, blue: 0.68) // = secondaryText, 7.0:1
    static let cursor = playGreen
    static let loopShade = accentOrange.opacity(0.12)
    static let rhythm = Color(red: 0.68, green: 0.68, blue: 0.68)
    // Note-feedback verdicts
    static let judgeRed = Color(red: 1.0, green: 0.50, blue: 0.46) // >=4.5:1 on panel/panelAlt
    static let judgeAmber = Color(red: 0.90, green: 0.66, blue: 0.25)
    static let lyric = Color(red: 0.78, green: 0.73, blue: 0.60)

    /// Muted per-track color bars (track list + mixer strips), cycled
    /// by track index. Deliberately desaturated so the chrome stays
    /// gray and only play/selection accents stand out.
    static func trackColor(_ index: Int) -> Color {
        let palette: [Color] = [
            Color(red: 0.85, green: 0.52, blue: 0.24),
            Color(red: 0.62, green: 0.62, blue: 0.62),
            Color(red: 0.72, green: 0.58, blue: 0.42),
            Color(red: 0.78, green: 0.44, blue: 0.30),
            Color(red: 0.55, green: 0.55, blue: 0.55),
            Color(red: 0.70, green: 0.50, blue: 0.50),
            Color(red: 0.88, green: 0.66, blue: 0.34),
            Color(red: 0.48, green: 0.48, blue: 0.48),
        ]
        return palette[((index % palette.count) + palette.count)
                       % palette.count]
    }
}

extension View {
    /// Card surface inside a chrome container: panel fill, hairline
    /// border, shared radius. Used by inspector summary, tone
    /// sections and mixer strips so their junctions match.
    func panelCard() -> some View {
        background(Theme.panel)
            .cornerRadius(Theme.panelRadius)
            .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
                .stroke(Theme.hairline, lineWidth: 1))
    }

    /// Inset well inside a card (chord box, search field): one step
    /// darker than the card, same radius/border language.
    func insetCard() -> some View {
        background(Theme.inset)
            .cornerRadius(Theme.panelRadius)
            .overlay(RoundedRectangle(cornerRadius: Theme.panelRadius)
                .stroke(Theme.hairline, lineWidth: 1))
    }
}
