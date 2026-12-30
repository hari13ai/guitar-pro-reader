#!/usr/bin/env python3
"""Logic self-check for the Top-5 feature set (no Swift toolchain).

Two layers:
1. Static invariants: the new files/APIs exist, are wired into the
   UI, and every new user-facing string goes through Localization.
2. Algorithm mirrors: the pure math behind backing-track sync,
   two-digit fret entry, measure validation, MusicXML durations and
   the WAV header is re-derived here and checked against the values
   the Swift code must produce (constants are read from the Swift
   sources so drift fails the check).
"""
import hashlib
import plistlib
import re
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def read(rel):
    return (ROOT / rel).read_text()


# --- 1. Files and wiring -------------------------------------------------
for rel in ["Sources/GPCore/Exporters.swift",
            "Sources/GPApp/LibraryStore.swift",
            "Sources/GPApp/BackingTrack.swift",
            "Sources/GPApp/ExportService.swift",
            "Sources/GPApp/LibraryView.swift"]:
    check((ROOT / rel).exists(), f"{rel} missing")

store = read("Sources/GPApp/DocumentStore.swift")
content = read("Sources/GPApp/ContentView.swift")
canvas = read("Sources/GPApp/TabCanvasView.swift")
panels = read("Sources/GPApp/Panels.swift")
library = read("Sources/GPApp/LibraryStore.swift")
backing = read("Sources/GPApp/BackingTrack.swift")
exporters = read("Sources/GPCore/Exporters.swift")
export_service = read("Sources/GPApp/ExportService.swift")

wiring = [
    (library, "SHA256.hash", "library is not hash-keyed"),
    (library, "importFiles", "batch import missing"),
    (library, "groupedByArtist", "artist grouping missing"),
    (library, "toggleFavorite", "favorites missing"),
    (store, "applyState", "per-song state restore missing"),
    (store, "captureState", "per-song state capture missing"),
    (backing, "AVAudioPlayer", "backing player missing"),
    (backing, "enableRate", "backing rate sync missing"),
    (backing, "IOPMAssertionCreateWithName", "macOS wake lock missing"),
    (backing, "isIdleTimerDisabled", "iOS wake lock missing"),
    (canvas, "measureHighlight", "cursor modes missing"),
    (canvas, "DragGesture", "drag-select loop missing"),
    (canvas, "issueMeasures", "measure error line missing"),
    (store, "applyTechniqueKey", "technique keys missing"),
    (store, "copySelection", "selection clipboard missing"),
    (store, "writeNoteFromFretboard", "fretboard write missing"),
    (export_service, "func stems", "stems export missing"),
    (export_service, "pdfData", "PDF export missing"),
    (exporters, "MusicXMLWriter", "MusicXML export missing"),
    (exporters, "WavWriter", "WAV export missing"),
    (content, "LibraryView", "library UI not presented"),
    (content, "focusMode", "focus mode not in layout"),
    (panels, "backingTrack", "backing panel missing"),
]
for text, token, message in wiring:
    check(token in text, message)

# No hard-coded Chinese UI strings in the new views (all localized).
for rel in ["Sources/GPApp/LibraryView.swift"]:
    check(not re.search(r'"[^"]*[\u4e00-\u9fff]', read(rel)),
          f"{rel} contains unlocalized Chinese text")

# Info.plist document types cover the required extensions.
with open(ROOT / "Info.plist", "rb") as handle:
    info = plistlib.load(handle)
exts = set()
for decl in info.get("UTImportedTypeDeclarations", []):
    exts |= set(decl.get("UTTypeTagSpecification", {})
                .get("public.filename-extension", []))
check({"gp", "gpx", "gp5", "gp4", "gp3"} <= exts,
      f"document type extensions incomplete: {sorted(exts)}")

# --- 2. Algorithm mirrors ------------------------------------------------

# Backing sync: position = offset + scoreSeconds(at speed 1), rate =
# speed, negative position becomes a start delay of -pos/rate.
def backing_cue(offset_ms, score_seconds, speed, count_in=0.0):
    rate = min(2.0, max(0.5, speed))
    position = offset_ms / 1000 + score_seconds
    delay = count_in
    if position < 0:
        delay += -position / rate
        position = 0.0
    return position, delay, rate

check(backing_cue(2000, 0, 1) == (2.0, 0.0, 1.0), "cue: intro offset")
check(backing_cue(2000, 10, 0.5) == (12.0, 0.0, 0.5), "cue: slowed")
pos, delay, rate = backing_cue(-1500, 0, 0.5)
check((pos, delay, rate) == (0.0, 3.0, 0.5), "cue: negative offset delay")
check(backing_cue(0, 5, 0.3)[2] == 0.5, "cue: rate clamped at 0.5")
# After t real seconds at rate r the file position advances r*t,
# matching score seconds advancing speed*t (for speed >= 0.5).
for speed in (0.5, 0.75, 1.0, 1.5):
    position, _, rate = backing_cue(1000, 4, speed)
    check(abs((position + rate * 8) - (1 + 4 + speed * 8)) < 1e-9,
          f"cue: drift at speed {speed}")

# Two-digit fret entry (ContentView.handleKey): second digit within
# 0.8 s merges when the result is <= 36.
def fret_entry(digits, gaps):
    value, last, last_time, now = None, None, -10.0, 0.0
    for digit, gap in zip(digits, gaps):
        now += gap
        if last is not None and now - last_time < 0.8 \
                and last * 10 + digit <= 36:
            value, last = last * 10 + digit, None
        else:
            value, last = digit, digit
        last_time = now
    return value

check(fret_entry([1, 2], [0, 0.3]) == 12, "fret: two-digit merge")
check(fret_entry([1, 2], [0, 1.0]) == 2, "fret: slow digits separate")
check(fret_entry([3, 9], [0, 0.3]) == 9, "fret: >36 does not merge")
check("previous * 10 + digit <= 36" in content,
      "fret merge rule drifted from ContentView")

# Measure validation: summed beat quarters vs time signature.
def beat_quarters(duration, dots=0, tuplet=(0, 0)):
    value = 4.0 / duration
    extra = value
    for _ in range(dots):
        extra /= 2
        value += extra
    if tuplet[0] and tuplet[1]:
        value *= tuplet[1] / tuplet[0]
    return value

check(abs(sum(beat_quarters(d) for d in [4, 4, 4, 4]) - 4) < 1e-9,
      "measure: 4/4 complete")
check(abs(beat_quarters(8, tuplet=(3, 2)) * 3 - 1) < 1e-9,
      "measure: eighth triplets")
check(abs(beat_quarters(4, dots=1) - 1.5) < 1e-9, "measure: dotted")
check("1e-6" in exporters, "validator tolerance drifted")

# MusicXML divisions: read from Swift, 64th triplet must be integral.
match = re.search(r"static let divisions = (\d+)", exporters)
check(match is not None, "MusicXML divisions constant not found")
if match:
    divisions = int(match.group(1))
    check(divisions % 16 == 0, "divisions not divisible by 16")
    triplet_64th = divisions / 16 / 3 * 2
    check(triplet_64th == int(triplet_64th),
          "64th triplet duration not integral")

# WAV header layout produced by WavWriter (44-byte PCM header).
def wav_header(frames, sample_rate=44100):
    data_size = frames * 4
    return struct.pack(
        "<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + data_size, b"WAVE",
        b"fmt ", 16, 1, 2, sample_rate, sample_rate * 4, 4, 16,
        b"data", data_size)

header = wav_header(44100)
check(len(header) == 44 and header[:4] == b"RIFF"
      and struct.unpack("<I", header[40:44])[0] == 44100 * 4,
      "WAV header layout")
check("36 + dataSize" in exporters, "WAV RIFF size drifted")

# Content hash: SHA-256 hex, 64 chars (library file naming).
digest = hashlib.sha256(b"score").hexdigest()
check(len(digest) == 64 and "%02x" in library, "hash format")

# Loop range normalization (selectMeasureRange).
def normalize_range(start, end, count):
    last = max(0, count - 1)
    a = min(max(0, start), last)
    b = min(max(0, end), last)
    return min(a, b), max(a, b)

check(normalize_range(5, 2, 10) == (2, 5), "range: reversed drag")
check(normalize_range(-3, 99, 10) == (0, 9), "range: clamped")

if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("Top-5 logic checks passed.")
