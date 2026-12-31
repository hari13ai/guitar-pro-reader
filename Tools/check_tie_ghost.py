#!/usr/bin/env python3
"""Tie/ghost rendering anchors.

(0) in tab = tie destination (or ghost) on an open string, not a
rest or misparse. Tie marking lives on the destination note
(GP binary type 2, GPIF destination="true", alphaTab
isTieDestination), so the arc must be drawn from the origin note
into the destination, including across system breaks (fallback
mark). Ghost notes share the parentheses but are dimmed.
"""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
tab = (root / "Sources/GPApp/TabCanvasView.swift").read_text()
gpif = (root / "Sources/GPCore/GpifParser.swift").read_text()
io = (root / "Sources/GPCore/ScoreIO.swift").read_text()
checks = [
    ("isTieOrigin" in tab, "arc drawn from tie origin"),
    ("rawNextBeat" in tab, "tie across system break keeps mark"),
    ('attributes["destination"] == "true"' in gpif,
     "GPIF destination attribute parsed"),
    ('<Tie destination=\\"true\\">' in io, "GPIF tie export form"),
    ("ghostNote)\n                    || note.techniques.contains(.tie)" in tab
     or "ghost/tie = (n)" in tab, "(n) label for ghost/tie"),
]
bad = [m for ok, m in checks if not ok]
for ok, m in checks:
    print(("OK  " if ok else "FAIL"), m)
sys.exit(1 if bad else 0)
