#!/usr/bin/env python3
"""Scroll occupancy anchors: per-system virtualized rows, no
per-frame geometry probe / hover tracking on the full-height
score document, scoped row inputs."""
import pathlib, sys
src = pathlib.Path(__file__).resolve().parent.parent / "Sources/GPApp/TabCanvasView.swift"
s = src.read_text()
checks = {
    "LazyVStack rows": "LazyVStack(spacing: 0)" in s,
    "row inputs scoped": "selectionInRow" in s and "loopInRow" in s,
    "no preference probe": "TabScrollOffsetKey" not in s,
    "no hoverTip on score": ".hoverTip(language.t(.tipScoreCanvas))" not in s,
    "observer kept": "ScrollOffsetObserver" in s,
    "120pt quantization": "/ 120" in s,
    "manual scroll disengages follow": "willStartLiveScrollNotification" in s and "store.followPlayback = false" in s,
}
bad = [k for k, v in checks.items() if not v]
print("FAIL", bad) if bad else print("check_scroll_perf OK")
sys.exit(1 if bad else 0)
