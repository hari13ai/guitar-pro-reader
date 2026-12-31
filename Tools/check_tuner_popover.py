#!/usr/bin/env python3
"""Tuner popover: transport-row switch, arc gauge, color scale."""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
panels = (root / "Sources/GPApp/Panels.swift").read_text()
content = (root / "Sources/GPApp/ContentView.swift").read_text()
loc = (root / "Sources/GPApp/Localization.swift").read_text()
checks = {
    "popover view exists": "struct TunerPopoverView" in panels,
    "old panel tuner removed": "tunerView" not in panels
        and "PanelSection(title: language.t(.tuner))" not in panels,
    "transport tuningfork button": '"tuningfork"' in content
        and ".popover(isPresented: $showTuner" in content,
    "arc gauge canvas": "Canvas" in panels and "stride(from: -50" in panels,
    "color scale": all(x in panels for x in
                       ["...5: return Theme.playGreen", "...15:",
                        "...30:", "Theme.judgeRed"]),
    "in-tune glow": "shadow(color: inTune" in panels,
    "flat sharp indicators": "♭" in panels and "♯" in panels,
    "big note": "noteSize: CGFloat = 68" in panels and "size: noteSize" in panels,
    "needle smoothing": "spring(response: 0.22" in panels
        and "dampingFraction: 0.95" in panels,
    "stabilized reading": "live.tunerReading" in panels
        and "detectedFrequency" not in panels,
    "no needle snap to center": "displayedCents = 0" not in panels,
    "string chips": "stringChips" in panels,
    "tip localized": ".tipTuner:" in loc,
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
