#!/usr/bin/env python3
"""Logic self-check for Top10 items 1-5 (basic, no Swift toolchain).

1. Focus Track highlight (transport button, F button, dimming,
   badge, live restart on toggle/track change).
2. Fixed tempo + live speed change during playback.
3. Cmd+K command palette (search filter mirror).
4. Polyphonic tuner basic (hold/decay mirror, chord analysis
   chaining without stealing note-feedback frames).
5. Per-note performance params (clamp mirror, persistence,
   dynamics/technique UI entry).

Static wiring is checked against the Swift sources; pure logic
is re-derived here with constants read from Swift so drift fails.
"""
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


content = read("Sources/GPApp/ContentView.swift")
panels = read("Sources/GPApp/Panels.swift")
playback = read("Sources/GPApp/PlaybackController.swift")
loc = read("Sources/GPApp/Localization.swift")

# --- 1. Focus Track highlight -------------------------------------------
for token, message in [
    ('chromeButton(systemName: "target"', "transport focus button missing"),
    ('MSButton(label: "F"', "track-row F button missing"),
    (".opacity(dimmed ? 0.45 : 1)", "non-focused tracks not dimmed"),
    ("focusTrackOn", "focus badge missing"),
    ("restartForSettingChange()", "live restart helper missing"),
]:
    check(token in content, message)
# Focus toggle must restart in every entry point, not only set state.
check(content.count("store.focusTrack.toggle()") >= 2
      and "if store.focusTrack { restartForSettingChange() }"
      in content,
      "focus toggle/track-change does not restart playback")

# --- 2. Fixed tempo + live speed ----------------------------------------
check("syncCoarsePositionForRestart" in playback,
      "playback position sync missing")
check("interpolatedQuarter(at: Date())" in playback,
      "restart sync does not use interpolated playhead")
check("setSpeedLive" in content and "setSpeedLive" in panels
      or "syncCoarsePositionForRestart" in panels,
      "live speed path missing in ContentView/Panels")
# Speed slider binds through setSpeedLive (per-tick), not $store.speed.
check("set: { setSpeedLive($0) }" in content,
      "transport speed slider is not live")
check("if store.fixedTempo { return store.score.tempo }" in content,
      "LCD does not show fixed tempo")
check("onChange(of: store.fixedTempo)" in panels,
      "fixed-tempo toggle does not restart playback")
check('"lock.fill"' in content, "fixed-tempo lock button missing")

def clamp_speed(value):
    return min(1.5, max(0.3, value))

check(clamp_speed(2.0) == 1.5 and clamp_speed(0.1) == 0.3
      and clamp_speed(0.75) == 0.75, "speed clamp mirror")
check("min(1.5, max(0.3, value))" in content,
      "speed clamp drifted from ContentView")

# --- 3. Command palette --------------------------------------------------
for token, message in [
    ("CommandPaletteView", "palette view missing"),
    ("CommandPaletteFilter", "palette filter missing"),
    ('case "cmd+k":', "Cmd+K handler missing"),
    ('case "k": key = "cmd+k"', "macOS Cmd+K monitor missing"),
    ("paletteCommands", "palette command list missing"),
    ("onMoveCommand", "palette arrow navigation missing"),
    ("onExitCommand", "palette Esc handling missing"),
]:
    check(token in content or token in panels, message)

def palette_filter(commands, query):
    tokens = query.lower().split()
    if not tokens:
        return list(commands)
    matched = [(i, c) for i, c in enumerate(commands)
               if all(t in (c[0] + " " + c[1] + " " + c[2]).lower()
                      for t in tokens)]
    matched.sort(key=lambda pair: (
        not pair[1][0].lower().startswith(tokens[0]), pair[0]))
    return [c for _, c in matched]

cmds = [("Play / Pause", "", "bofang"), ("Toggle Loop", "", "xunhuan"),
        ("Loop Range", "", ""), ("Open Tuner", "", "tiaoyin")]
check(palette_filter(cmds, "") == cmds, "palette: empty query")
check([c[0] for c in palette_filter(cmds, "loop")]
      == ["Loop Range", "Toggle Loop"],
      "palette: title-prefix ranks first")
check([c[0] for c in palette_filter(cmds, "toggle loop")]
      == ["Toggle Loop"], "palette: all tokens must match")
check([c[0] for c in palette_filter(cmds, "tiaoyin")]
      == ["Open Tuner"], "palette: keyword alias matches")
check(palette_filter(cmds, "zzz") == [], "palette: no match")

# --- 4. Polyphonic tuner -------------------------------------------------
for token, message in [
    ("PolyTunerModel", "poly tuner model missing"),
    ("PolyTunerState", "poly tuner state missing"),
    ("wantsChordAnalysis = true", "chord analysis not enabled"),
    ("previousHandler?(frame)",
     "poly tuner steals feedback pitch frames"),
    ("polyStringList", "per-string poly UI missing"),
    ("tunerPoly", "poly mode picker missing"),
]:
    check(token in panels, message)

match = re.search(r"static let holdSeconds = ([\d.]+)", panels)
check(match is not None, "poly hold constant not found")
hold = float(match.group(1)) if match else 1.2

class PolyState:
    def __init__(self):
        self.conf = {}
        self.seen = {}
        self.cents = {}

    def ingest(self, chord, primary, now):
        for midi, conf in chord:
            self.conf[midi] = min(1, max(0, conf))
            self.seen[midi] = now
        if primary is not None:
            midi, conf = primary
            nearest = round(midi)
            self.cents[nearest] = (midi - nearest) * 100
            if nearest not in self.conf:
                self.conf[nearest] = min(1, max(0, conf))
                self.seen[nearest] = now
        for midi in [m for m, t in self.seen.items()
                     if now - t > hold]:
            del self.conf[midi], self.seen[midi]
            self.cents.pop(midi, None)

state = PolyState()
state.ingest([(40, 0.9), (45, 0.8), (50, 0.7)], (40.3, 0.95), now=0)
check(set(state.conf) == {40, 45, 50}, "poly: strum detects 3 strings")
check(abs(state.cents[40] - 30) < 1e-9, "poly: primary cents")
state.ingest([], None, now=hold - 0.1)
check(set(state.conf) == {40, 45, 50}, "poly: hold keeps strings lit")
state.ingest([], None, now=hold + 0.1)
check(state.conf == {} and state.cents == {},
      "poly: stale strings expire after hold")
state.ingest([(64, 1.7)], None, now=10)
check(state.conf[64] == 1, "poly: confidence clamped")

# --- 5. Per-note performance params --------------------------------------
for token, message in [
    ("NotePerformanceParams", "note params data missing"),
    ("NotePerformanceStore", "note params store missing"),
    ("NotePerformanceSection", "note params UI missing"),
    ("notePerformanceParams.v1", "note params persistence key missing"),
    ("Dynamics.velocities[index]", "dynamics presets missing"),
    ("store.toggleTechnique(technique)",
     "technique toggles not wired to score model"),
]:
    check(token in panels, message)
check("NotePerformanceSection(store: store" in panels,
      "note performance section not in EditPanel")

def clamp_params(timing, duration, attack):
    return (min(100, max(-100, timing)),
            min(1.5, max(0.25, duration)),
            min(2, max(0, attack)))

check(clamp_params(250, 3.0, 9) == (100, 1.5, 2),
      "note params clamp high")
check(clamp_params(-250, 0.01, -1) == (-100, 0.25, 0),
      "note params clamp low")
check(clamp_params(0, 1, 1) == (0, 1, 1), "note params default")
for token in ["min(100, max(-100,", "min(1.5, max(0.25,",
              "min(2, max(0, pickAttack))"]:
    check(token in panels, f"note params clamp drifted: {token}")

# --- Localization completeness for new keys ------------------------------
new_keys = re.findall(r"case ((?:focusTrackHint|fixedTempoHint|"
                      r"commandPalette|tunerPoly|notePerformance)"
                      r"[\w, ]*)", loc)
for key in ["focusTrackHint", "tipFocusTrack", "fixedTempoHint",
            "liveSpeedHint", "commandPalette", "commandPaletteHint",
            "tunerMono", "tunerPoly", "polyTunerHint",
            "notePerformance", "notePerfHint", "timingOffset",
            "durationScale", "dynamicsLabel", "pickAttack"]:
    check(re.search(rf"\.{key}: \(", loc) is not None,
          f"localization entry missing: {key}")

if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("Top10 #1-5 logic checks passed.")
