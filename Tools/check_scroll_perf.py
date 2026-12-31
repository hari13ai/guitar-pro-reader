#!/usr/bin/env python3
"""Scroll occupancy anchors: per-system windowed rows (bounded
instantiation; LazyVStack retained every visited row and made
per-frame SwiftUI graph cost grow with scroll history), no
per-frame geometry probe / hover tracking on the full-height
score document, scoped row inputs, score rows hidden from the
accessibility graph, no full-height background layer."""
import pathlib, sys
src = pathlib.Path(__file__).resolve().parent.parent / "Sources/GPApp/TabCanvasView.swift"
s = src.read_text()
checks = {
    "windowed rows": "ForEach(windowSystems" in s
        and "LazyVStack(spacing" not in s,
    "rows AX-hidden": s.count(".accessibilityHidden(true)") >= 3,
    "no full-height background":
        ".background(Theme.background)\n                    .contentShape" not in s,
    "row inputs scoped": "selectionInRow" in s and "loopInRow" in s,
    "no preference probe": "TabScrollOffsetKey" not in s,
    "no hoverTip on score": ".hoverTip(language.t(.tipScoreCanvas))" not in s,
    "observer kept": "ScrollOffsetObserver" in s,
    "120pt quantization": "/ 120" in s,
    "manual scroll disengages follow": "willStartLiveScrollNotification" in s and "store.followPlayback = false" in s,
    # Windowed rows are offset inside a ZStack whose intrinsic
    # height is one row; without topLeading the full-height frame
    # centers them at contentHeight/2 (blank score when paused).
    # .focusable() on the full-height scroll content installs an
    # NSAutomaticFocusRing layer sized to the whole document;
    # CA copied its image every commit (CPU 100%, ~2 Hz frames).
    "no focusable score content": "\n                    .focusable()" not in s,
    "content frame topLeading":
        "height: max(1, layout.contentHeight),\n                           alignment: .topLeading)" in s,
}
bad = [k for k, v in checks.items() if not v]
print("FAIL", bad) if bad else print("check_scroll_perf OK")
sys.exit(1 if bad else 0)
