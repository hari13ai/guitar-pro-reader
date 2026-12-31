import pathlib, sys
# Multi-track lag root-cause fixes (measured on Shine On, 16 tracks /
# 348 measures): PitchName.preferFlats scanned all 9,201
# non-percussion notes per call and was called from view bodies on
# every 15 Hz playback publish and every 60 pt of scroll; the score
# tile drew ~10 systems into a ~25 MB Retina raster to show 4.
root = pathlib.Path(__file__).parent.parent
def read(p): return (root / p).read_text()
store = read('Sources/GPApp/DocumentStore.swift')
tab = read('Sources/GPApp/TabCanvasView.swift')
finger = read('Sources/GPApp/FingerboardView.swift')
content = read('Sources/GPApp/ContentView.swift')
panels = read('Sources/GPApp/Panels.swift')
feedback = read('Sources/GPApp/FeedbackViews.swift')
theory = read('Sources/GPCore/MusicTheory.swift')
layout = read('Sources/GPCore/TabLayout.swift')
views = tab + finger + content + panels + feedback
checks = {
 'preferFlats cached in refreshDerived':
     'preferFlats = PitchName.preferFlats(score: score)' in store,
 'no view-body preferFlats full scan':
     'PitchName.preferFlats' not in views,
 'views use cached verdict': views.count('store.preferFlats') >= 12,
 'chord timeline reuses cached verdict':
     'preferFlats: preferFlats)' in store
     and 'preferFlats: Bool? = nil' in theory,
 'note counts cached': 'trackNoteCounts = score.tracks.map' in store
     and 'track.noteCount' not in content
     and 'score.noteCount' not in content,
 'issue indexes cached by track':
     'issueIndexesByTrack[selectedTrackIndex]' in store,
 'tile margin one system each side':
     'viewportSize.height + 2 * systemHeight' in tab
     and 'viewportSize.width + 800' in tab,
 'no +-1 system tile overdraw':
     'firstSystem = max(0, firstSystem - 1)' not in tab,
 'measure placement direct lookup':
     'func measurePlacement(forMeasure' in layout
     and 'layout.measures.first' not in tab,
 'scroll observer re-attach guard':
     'enclosingScrollView?.contentView' in tab,
 'fingerboard activeNotes once per body':
     finger.count('let notes = activeNotes') == 1
     and 'fretboardCanvas(notes: notes)' in finger
     and 'pianoCanvas(notes: notes)' in finger,
 'chord current binary search':
     'Binary search (timeline is quarter-sorted)' in theory,
 'chord fallback sweep not quadratic':
     'var covered = Set<Int>()' in theory
     and 'timeline.contains(where:' not in theory,
}
for k, v in checks.items():
    print(('PASS' if v else 'FAIL'), k)
sys.exit(0 if all(checks.values()) else 1)
