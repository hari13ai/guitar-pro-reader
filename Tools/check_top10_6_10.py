#!/usr/bin/env python3
"""Logic self-check for Top10 items 6-10 (basic versions).

6 drum piece mix, 7 MusicXML import, 8 jianpu display model,
9 two-voice / drum-matrix editing, 10 iCloud library sync with
local fallback. No Swift toolchain on this host: static wiring
assertions plus Python mirrors of the pure math/logic, with
constants read from the Swift sources so drift fails here.
"""
import math
import re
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
synth = read("Sources/GPCore/Synth.swift")
exporters = read("Sources/GPCore/Exporters.swift")
theory = read("Sources/GPCore/MusicTheory.swift")
library = read("Sources/GPApp/LibraryStore.swift")

# --- Static wiring -------------------------------------------------------
wiring = [
    (model, "enum DrumPiece", "#6 DrumPiece missing"),
    (model, "struct DrumMixSettings", "#6 DrumMixSettings missing"),
    (model, "var drumMix: DrumMixSettings?",
     "#6 Track.drumMix missing"),
    (model, "forKey: .drumMix",
     "#6 drumMix not decoded (old docs must still decode)"),
    (synth, "drumMixOverrides", "#6 render override missing"),
    (synth, "hasDrumPan", "#6 panned-drum side render missing"),
    (synth, "drumSide: -1", "#6 left side render missing"),
    (synth, "drumSide: 1", "#6 right side render missing"),
    (synth, "effectKey = trackIndex * 4",
     "#6 per-side effect state key missing"),
    (synth, "mix.gain(forPitch: pitch)",
     "#6 per-note drum gain not applied"),
    (exporters, "enum MusicXMLReader", "#7 reader missing"),
    (exporters, "shouldResolveExternalEntities = false",
     "#7 XXE guard missing"),
    (exporters, "meta-inf/container.xml", "#7 .mxl container missing"),
    (exporters, "maxInputBytes", "#7 input cap missing"),
    (theory, "enum Jianpu", "#8 Jianpu missing"),
    (theory, "func measureText", "#8 measure text missing"),
    (model, "enum VoiceEditor", "#9 VoiceEditor missing"),
    (model, "struct DrumMatrix", "#9 DrumMatrix missing"),
    (library, "func syncNow()", "#10 syncNow missing"),
    (library, "no-icloud-container",
     "#10 local fallback reason missing"),
    (library, "mergeManifests", "#10 manifest merge missing"),
    (library, "url(forUbiquityContainerIdentifier: nil)",
     "#10 ubiquity container lookup missing"),
    (library, "var updatedAt: Date?",
     "#10 SongState.updatedAt must stay optional"),
]
for text, token, message in wiring:
    check(token in text, message)

# --- #6 drum piece mapping + gain/pan mirror -----------------------------
PIECES = {}
for piece, pitches in [("kick", [35, 36]), ("snare", [38, 40]),
                       ("hiHat", [42, 44, 46]),
                       ("toms", [41, 43, 45, 47, 48, 50]),
                       ("cymbals", [49, 51, 52, 53, 55, 57, 59])]:
    for pitch in pitches:
        PIECES[pitch] = piece
        check(re.search(rf"case [0-9, ]*\b{pitch}\b", model) is not None,
              f"#6 pitch {pitch} not in Swift mapping")


def piece(pitch):
    return PIECES.get(pitch, "other")


check(piece(36) == "kick" and piece(38) == "snare"
      and piece(42) == "hiHat" and piece(45) == "toms"
      and piece(49) == "cymbals" and piece(56) == "other",
      "#6 piece mapping mirror")


def drum_gain(mixes, pitch):
    mix = mixes.get(piece(pitch), {})
    if mix.get("muted"):
        return 0.0
    if any(m.get("solo") for m in mixes.values()) \
            and not mix.get("solo"):
        return 0.0
    return min(1.5, max(0.0, mix.get("volume", 1.0)))


check(drum_gain({}, 36) == 1.0, "#6 default unity")
check(drum_gain({"kick": {"volume": 0.5}}, 36) == 0.5, "#6 volume")
check(drum_gain({"kick": {"muted": True, "solo": True}}, 36) == 0,
      "#6 mute wins over solo")
check(drum_gain({"snare": {"solo": True}}, 36) == 0,
      "#6 solo silences others")
check(drum_gain({"snare": {"solo": True}}, 38) == 1.0,
      "#6 solo piece audible")
check(drum_gain({"kick": {"volume": 9}}, 36) == 1.5, "#6 clamp 1.5")


def pan_coeffs(pan):
    angle = (min(1, max(-1, pan)) + 1) * math.pi / 4
    return math.cos(angle), math.sin(angle)


left, right = pan_coeffs(0)
check(abs(left - right) < 1e-12
      and abs(left - 0.7071067811865476) < 1e-12, "#6 center pan")
check(pan_coeffs(-1) == (1.0, 0.0), "#6 hard left")
# Side-render normalization: center piece coefficient / 0.7071 = 1,
# so a centered piece matches mono level in each side buffer.
check(abs(pan_coeffs(0)[0] / 0.7071067811865476 - 1) < 1e-12,
      "#6 side normalization")
check("0.7071067811865476" in synth, "#6 normalization drifted")

# --- #7 MusicXML pitch/duration mirror -----------------------------------
STEP = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}


def xml_pitch(step, alter, octave):
    return min(127, max(0, STEP[step] + round(alter)
                        + (octave + 1) * 12))


check(xml_pitch("C", 0, 4) == 60, "#7 C4=60")
check(xml_pitch("E", -1, 4) == 63, "#7 Eb4=63")
check(xml_pitch("F", 1, 3) == 54, "#7 F#3=54")


def match_duration(quarters):
    best, best_err = ("quarter", 0), 1e18
    for name, value in [("whole", 4), ("half", 2), ("quarter", 1),
                        ("eighth", .5), ("16th", .25),
                        ("32nd", .125), ("64th", .0625)]:
        total, extra = value, value
        for dots in range(3):
            if dots:
                extra /= 2
                total += extra
            if abs(total - quarters) < best_err:
                best, best_err = (name, dots), abs(total - quarters)
    return best


# divisions=1920 (writer) -> quarter=1920 units, dotted eighth=1440.
check(match_duration(1920 / 1920) == ("quarter", 0), "#7 quarter")
check(match_duration(1440 / 1920) == ("eighth", 1), "#7 dotted 8th")
# Eighth triplet: written 640/1920, un-scale x3/2 -> 0.5 = eighth.
check(match_duration(640 / 1920 * 3 / 2) == ("eighth", 0),
      "#7 triplet un-scale")
check("quarters * Double(actual)" in exporters,
      "#7 tuplet un-scale drifted")
check("noteChord" in exporters and "voiceBeats" in exporters,
      "#7 chord merge missing")

# --- #8 jianpu mirror ------------------------------------------------------
def jianpu(pitch, key):
    tonic = (key * 7) % 12
    offset = (pitch - tonic) % 12
    scale = [0, 2, 4, 5, 7, 9, 11]
    if offset in scale:
        degree, accidental = scale.index(offset) + 1, 0
    elif key < 0:
        degree = {1: 2, 3: 3, 6: 5, 8: 6, 10: 7}[offset]
        accidental = -1
    else:
        degree = {1: 1, 3: 2, 6: 4, 8: 5, 10: 6}[offset]
        accidental = 1
    reference = 60 + tonic if tonic <= 6 else 48 + tonic
    dots = math.floor((pitch - reference) / 12)
    return degree, accidental, dots


check(jianpu(60, 0) == (1, 0, 0), "#8 C major tonic")
check(jianpu(67, 0) == (5, 0, 0), "#8 C major 5")
check(jianpu(72, 0) == (1, 0, 1), "#8 octave dot above")
check(jianpu(59, 0) == (7, 0, -1), "#8 7 below tonic dot below")
check(jianpu(61, 0) == (1, 1, 0), "#8 C# = #1")
check(jianpu(55, 1) == (1, 0, 0), "#8 G major tonic (nearest C4)")
check(jianpu(67, 1) == (1, 0, 1), "#8 G4 dot above")
check(jianpu(66, 1) == (7, 0, 0), "#8 G major F# = 7")
check(jianpu(63, -3) == (1, 0, 0), "#8 Eb major tonic")
check(jianpu(61, -3) == (7, -1, -1), "#8 flat key b7 below tonic")
check("1=\\(name)" in theory, "#8 key label drifted")

# --- #9 voice / drum matrix mirror -----------------------------------------
def matrix_steps(numerator, denominator, step_quarters=0.25):
    return min(64, max(1, round(numerator * 4 / denominator
                                / step_quarters)))


check(matrix_steps(4, 4) == 16, "#9 4/4 = 16 steps")
check(matrix_steps(3, 4) == 12, "#9 3/4 = 12 steps")
check(matrix_steps(6, 8) == 12, "#9 6/8 = 12 steps")
# Quantize: beat at 0.26 quarters -> step 1; at 3.9 -> step 16
# (out of range for 16 steps, dropped on read).
check(round(0.26 / 0.25) == 1 and round(3.9 / 0.25) == 16,
      "#9 step quantization")
check("preserved" in model and "never deletes" in model,
      "#9 non-row notes must be preserved on apply")
check("copy.id = UUID()" in model,
      "#9 copyVoice must mint fresh ids")
check("min(4, max(1, count))" in model,
      "#9 basic editor voice cap drifted")

# --- #10 sync merge mirror ---------------------------------------------------
def merge(local, remote):
    entries = {e["id"]: dict(e) for e in remote["entries"]}
    for entry in local["entries"]:
        if entry["id"] in entries:
            merged = entries[entry["id"]]
            merged["favorite"] = merged["favorite"] \
                or entry["favorite"]
            opened = [t for t in (merged["lastOpenedAt"],
                                  entry["lastOpenedAt"]) if t]
            merged["lastOpenedAt"] = max(opened) if opened else None
            merged["importedAt"] = min(merged["importedAt"],
                                       entry["importedAt"])
            if merged["folderID"] is None:
                merged["folderID"] = entry["folderID"]
        else:
            entries[entry["id"]] = dict(entry)
    states = dict(remote["states"])
    for hash_, state in local["states"].items():
        if hash_ in states:
            if (state.get("updatedAt") or 0) >= \
                    (states[hash_].get("updatedAt") or 0):
                states[hash_] = state
        else:
            states[hash_] = state
    return entries, states


local = {"entries": [{"id": "a", "favorite": True,
                      "lastOpenedAt": 10, "importedAt": 5,
                      "folderID": None},
                     {"id": "b", "favorite": False,
                      "lastOpenedAt": None, "importedAt": 6,
                      "folderID": "f1"}],
         "states": {"a": {"speed": 0.5, "updatedAt": 100}}}
remote = {"entries": [{"id": "a", "favorite": False,
                       "lastOpenedAt": 20, "importedAt": 3,
                       "folderID": "f2"},
                      {"id": "c", "favorite": False,
                       "lastOpenedAt": None, "importedAt": 7,
                       "folderID": None}],
          "states": {"a": {"speed": 0.75, "updatedAt": 50},
                     "c": {"speed": 1.0}}}
entries, states = merge(local, remote)
check(set(entries) == {"a", "b", "c"}, "#10 union keeps all")
check(entries["a"]["favorite"] is True, "#10 favorite OR")
check(entries["a"]["lastOpenedAt"] == 20, "#10 lastOpened max")
check(entries["a"]["importedAt"] == 3, "#10 importedAt min")
check(entries["a"]["folderID"] == "f2", "#10 folder survives")
check(states["a"]["speed"] == 0.5, "#10 newer state wins")
check(states["c"]["speed"] == 1.0, "#10 remote-only state kept")
check("localFallback" in library and "syncEnabled" in library,
      "#10 fallback path missing")

if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("Top10 #6-#10 logic checks passed.")
