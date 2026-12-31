#!/usr/bin/env python3
"""Playback-jank root-cause fixes (2026-12-31 Shine On sample,
1539 samples: main thread 440 in SwiftUI layout, ~208 blocked in
presentationLatency CoreAudio IPC from the 60 fps cursor,
Track.noteCount 25 via canPlayOrExport in view bodies,
effectiveTempoMap 19 + renderTrack scan on render threads;
playback CPU 42%, +manual scroll 45% -- scroll is not the cause).

Anchors + equivalence simulations for: cached presentation
latency, cached canPlayOrExport, effectiveTempoMap fast path,
renderTrack window measure culling, allocation-free bundled
sample lookup, de-observed TabCanvas/Mixer/Chord panels,
follow-scroll comfort band, cursor layer size.
"""
import pathlib, random, sys

root = pathlib.Path(__file__).parent.parent
def read(p): return (root / p).read_text()
playback = read('Sources/GPApp/PlaybackController.swift')
store = read('Sources/GPApp/DocumentStore.swift')
model = read('Sources/GPCore/Model.swift')
synth = read('Sources/GPCore/Synth.swift')
samples = read('Sources/GPApp/SampleLibrary.swift')
tab = read('Sources/GPApp/TabCanvasView.swift')
panels = read('Sources/GPApp/Panels.swift')

checks = {
    # presentationLatency: one query per engine/device config,
    # never from the per-frame cursor path.
    'latency cached value': 'cachedPresentationLatencyValue' in playback,
    'cursor reads cache': '- cachedPresentationLatency' in playback,
    'no live latency in interpolatedQuarter':
        playback.count('engine.outputNode.presentationLatency') == 1
        and '- engine.outputNode.presentationLatency' not in playback,
    'latency refreshed on engine start':
        'if cachedPresentationLatencyValue == nil' in playback
        and 'refreshPresentationLatency()' in playback,
    'latency invalidated on graph rebuild/device/config':
        playback.count('cachedPresentationLatencyValue = nil') >= 3,
    # canPlayOrExport must not scan all tracks in view bodies.
    'canPlay uses cached total':
        'totalNoteCount > 0' in store
        and 'score.noteCount > 0' not in store,
    'cached total quarters O(1)':
        'var cachedTotalQuarters' in store
        and 'store.cachedTotalQuarters' in tab,
    # effectiveTempoMap fast path + hoisted-map overloads.
    'tempoMap fast path': 'alreadyEffective' in model,
    'seconds tempoMap overload':
        'tempoMap map: [TempoPoint]' in model,
    'render session hoists tempoMap':
        'private let tempoMap: [TempoPoint]' in synth
        and 'segmentStartSeconds' in synth,
    'renderTrack culls measures by window':
        'quarterLow' in synth and 'quarterHigh' in synth
        and 'tailBound' in synth
        and 'for measureIndex in firstMeasure...lastMeasure' in synth,
    'renderTrack no whole-track enumerated scan':
        'for (measureIndex, measure) in track.measures.enumerated()'
        not in synth,
    'per-beat seconds reuse':
        'beatStartScoreSeconds' in synth,
    # Bundled sample lookup allocation-free per note.
    'bundled lookup no Set/sort/filter per note':
        'Array(Set(entries.map' not in samples
        and 'entries.filter { $0.root == root }' not in samples,
    # Big views no longer observe playback (15 Hz whole-body
    # invalidation); transitions via onReceive / tiny wrappers.
    'tab canvas not playback-observed':
        '@ObservedObject private var playback' not in tab
        and 'onReceive(playback.$currentMeasure)' in tab
        and 'onReceive(playback.$isPlaying)' in tab,
    'mixer strips not playback-observed':
        'struct PlaybackLevelMeter' in panels
        and 'PlaybackLevelMeter(playback: store.playback' in panels,
    'meter target no interpolatedQuarter waste':
        '.interpolatedQuarter(at: date)' not in panels,
    'chord library not playback-observed':
        'struct CurrentChordColumn' in panels
        and 'CurrentChordColumn(store: store)' in panels,
    # Follow-scroll comfort band satisfiable in small viewports
    # + one scroll per system per second.
    'follow margin viewport-relative':
        '(viewportSize.height - system.height) / 2' in tab
        and '- system.height\n' not in tab.split(
            'comfortablyVisible = system.y')[1][:200],
    'follow deduped per system':
        'lastFollowSystem == system.index' in tab,
    # Cursor layer is cursor-sized, not document-sized.
    'cursor layer not full-score framed':
        'height: max(1, layout.contentHeight),\n                   alignment: .topLeading)'
        not in tab,
    # Scroll virtualization retained, now bounded-window rows
    # (LazyVStack retained every visited row; see
    # check_scroll_perf).
    'windowed rows retained': 'ForEach(windowSystems' in tab,
}

# --- Equivalence: effectiveTempoMap fast path ---
def clamp_bpm(v):
    return min(400.0, max(10.0, v)) if v == v and abs(v) != float('inf') else 120.0

def slow_map(tempo, tmap):
    if not tmap:
        return [(0.0, clamp_bpm(tempo))]
    # Swift sorted(by: quarter) is stable: duplicates keep order.
    m = sorted(((min(4_000_000, max(0.0, q if q == q and abs(q) != float('inf') else (4_000_000 if q > 0 else 0.0))),
                clamp_bpm(b)) for q, b in tmap), key=lambda p: p[0])
    if m[0][0] > 0:
        m.insert(0, (0.0, clamp_bpm(tempo)))
    return m

def fast_map(tempo, tmap):
    if tmap and tmap[0][0] == 0:
        prev, ok = 0.0, True
        for q, b in tmap:
            if q < prev or q > 4_000_000 or q != q or b != clamp_bpm(b):
                ok = False
                break
            prev = q
        if ok:
            return list(tmap)
    return slow_map(tempo, tmap)

rng = random.Random(7)
tempo_ok = True
for _ in range(3000):
    n = rng.randrange(0, 6)
    tmap = [(rng.choice([0, 0, 4, 16, -2, 5_000_000]),
             rng.choice([60, 120, 500, 5, float('nan')]))
            for _ in range(n)]
    if rng.random() < 0.5:
        tmap.sort()
    if fast_map(120, tmap) != slow_map(120, tmap):
        tempo_ok = False
        break
checks['tempoMap fast path equivalent (sim)'] = tempo_ok

# --- Equivalence: bundled lookup scan vs old Set/sort/filter ---
def old_lookup(entries, pitch, velocity, perc):
    roots = sorted({r for r, _ in entries})
    root = min(roots, key=lambda r: abs(r - pitch))
    if perc and root != pitch:
        return None
    if not perc and abs(root - pitch) > 6:
        return None
    layers = sorted(l for r, l in entries if r == root)
    if len(layers) <= 1:
        wanted = layers[0] if layers else 0
    else:
        frac = (max(1, min(127, velocity)) - 1) / 126
        wanted = layers[min(len(layers) - 1, int(frac * len(layers)))]
    for r, l in entries:
        if r == root and l == wanted:
            return (r, l)
    return (root, layers[0])

def new_lookup(entries, pitch, velocity, perc):
    root, dist, prev = entries[0][0], abs(entries[0][0] - pitch), entries[0][0]
    for r, _ in entries:
        if r == prev:
            continue
        prev = r
        if abs(r - pitch) < dist:
            root, dist = r, abs(r - pitch)
    if perc and root != pitch:
        return None
    if not perc and abs(root - pitch) > 6:
        return None
    mine = [(r, l) for r, l in entries if r == root]
    if len(mine) <= 1:
        idx = 0
    else:
        frac = (max(1, min(127, velocity)) - 1) / 126
        idx = min(len(mine) - 1, int(frac * len(mine)))
    wanted = mine[idx][1]
    for r, l in entries:
        if r == root and l == wanted:
            return (r, l)
    return mine[0]

lookup_ok = True
for _ in range(3000):
    entries = sorted({(rng.randrange(30, 90, 3), rng.randrange(0, 3))
                      for _ in range(rng.randrange(1, 40))})
    pitch, vel = rng.randrange(20, 100), rng.randrange(1, 128)
    perc = rng.random() < 0.3
    if old_lookup(entries, pitch, vel, perc) != \
            new_lookup(entries, pitch, vel, perc):
        lookup_ok = False
        break
checks['bundled lookup equivalent (sim)'] = lookup_ok

# --- Culling bound: every beat passing the exact window filter
# lies inside the culled quarter span (single segment, const
# tempo for the sim; the Swift code converts through the tempo
# map and adds a +-1 quarter margin). ---
cull_ok = True
for _ in range(3000):
    bpm = rng.choice([40, 60, 90, 120, 200])
    speed = rng.choice([0.5, 1.0, 1.5])
    max_beat_q = rng.choice([1, 4, 8, 16])
    tail = max(7, max_beat_q * 60 / bpm / speed + 3)
    render_start = rng.uniform(0, 600)
    window_end = render_start + rng.uniform(1, 6)
    # beat start (perf seconds) passing filter:
    beat_q = rng.uniform(0, max_beat_q)
    beat_sec = beat_q * 60 / bpm / speed
    start = rng.uniform(render_start - max(7, beat_sec + 3), window_end)
    perf_low = render_start - tail
    if not (perf_low - 1e-9 <= start <= window_end + 1e-9):
        cull_ok = False
        break
checks['window culling bound covers filter (sim)'] = cull_ok

# --- Follow band: after centering, the cursor system is
# comfortably visible for any viewport >= one system, so the
# next trigger is a later system, not the next measure. ---
follow_ok = True
for viewport in (180, 250, 300, 450, 700, 1000):
    system_h = 177.0
    offset = 1000.0
    system_y = offset + viewport / 2 - system_h / 2  # centered
    margin = min(60, max(0, (viewport - system_h) / 2))
    comfortable = (system_y >= offset - 20
                   and system_y + system_h <= offset + viewport - margin)
    if viewport >= system_h and not comfortable:
        follow_ok = False
checks['follow band satisfiable after centering (sim)'] = follow_ok

bad = [k for k, v in checks.items() if not v]
for k, v in checks.items():
    print(('PASS' if v else 'FAIL'), k)
print('check_playback_perf', 'FAIL ' + str(bad) if bad else 'OK')
sys.exit(1 if bad else 0)
