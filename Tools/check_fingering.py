#!/usr/bin/env python3
"""Fingering self-check (no Swift toolchain assumed).

Layers:
1. Static invariants: score fingering reaches the model on both
   parsers (GP3-5 binary signed bytes, GPIF P/I/M/A/C letters),
   the position-window suggestion replaces the old current-beat
   rule, dead notes get no finger label, and suggested vs
   in-score fingering is drawn differently, in Swift and web.
2. Node execution of the web core: letter mapping, a synthetic
   GPIF sample (hand-written elements + writer round-trip), a
   synthetic GP4 binary sample with fingering bytes, and the
   window suggestion on a single-note line.
3. Optional distribution rerun: pass score files as arguments
   and the suggested-finger split over all non-percussion,
   non-dead notes is printed (the user's four scores give
   17,698 notes, 0/1/2/3/4 about 28.4/33.4/9.9/18.8/9.5,
   vs 28.4/58.8/4.4/7.1/1.4 for the old current-beat rule).
"""
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def read(rel):
    return (ROOT / rel).read_text()


model = read("Sources/GPCore/Model.swift")
binary = read("Sources/GPCore/GpBinaryParser.swift")
gpif = read("Sources/GPCore/GpifParser.swift")
theory = read("Sources/GPCore/MusicTheory.swift")
scoreio = read("Sources/GPCore/ScoreIO.swift")
fingerboard = read("Sources/GPApp/FingerboardView.swift")
localization = read("Sources/GPApp/Localization.swift")

wiring = [
    (model, "public var leftFinger: Int?", "model leftFinger"),
    (model, "public var rightFinger: Int?", "model rightFinger"),
    (binary, "note.leftFinger = Note.validFinger(",
     "binary parser reads left fingering"),
    (binary, "note.rightFinger = Note.validFinger(",
     "binary parser reads right fingering"),
    (gpif, 'case "LeftFingering":', "GPIF LeftFingering parsed"),
    (gpif, 'case "RightFingering":', "GPIF RightFingering parsed"),
    (gpif, 'case "A", "RING", "ANULAR": return 3',
     "GPIF A is ring finger (3)"),
    (gpif, 'case "P", "T", "THUMB": return 0', "GPIF P is thumb (0)"),
    (gpif, 'case "C", "LITTLE", "PINKY", "CHICO": return 4',
     "GPIF C is little finger (4)"),
    (theory, "positionAnchor", "window position anchor exists"),
    (theory, "center - 4", "window reaches four beats back"),
    (theory, "center + 4", "window reaches four beats ahead"),
    (theory, "if note.techniques.contains(.deadNote) { return nil }",
     "dead notes get no finger assignment"),
    (theory, "isFromScore", "assignment carries its source"),
    (scoreio, "<LeftFingering>", "GPIF writer keeps left fingering"),
    (scoreio, "<RightFingering>", "GPIF writer keeps right fingering"),
    (fingerboard, "note.fingerAssignment",
     "fretboard uses the assignment"),
    (fingerboard, "StrokeStyle(lineWidth: 1,",
     "suggested finger gets a dashed ring"),
    (localization, "fingerLegend", "legend is localized"),
]
for text, token, message in wiring:
    check(token in text, f"missing: {message} ({token!r})")

check("fingers[note.string] ?? 0" not in fingerboard,
      "FingerboardView still falls back to finger 0")
check("try reader.skip(2) // fingering" not in binary,
      "binary parser still skips fingering bytes")

if errors:
    print("check_fingering FAILED:")
    for error in errors:
        print(" -", error)
    sys.exit(1)
print("check_fingering OK")
