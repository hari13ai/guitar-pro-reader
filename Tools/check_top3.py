#!/usr/bin/env python3
"""Self-check for Top3: recording take (DI+wet punch-in/out),
latency/level calibration wizard, dirty-row re-render marking.

Two layers, mirroring Tools/check_feedback.py:
1. Static anchors: the take tap, punch gate, calibration math
   and row-scoped verdict versions are wired where they must be
   (and the old global verdict version no longer feeds rows).
2. Algorithm mirrors: punch gating (silence outside the region,
   segments per pass, timeline never shifts), -18 dBFS gain
   suggestion, latency estimate -> compensation, and dirty-row
   versioning (only touched rows change; next-event highlight
   moves dirty both rows; session resets dirty all) are
   re-derived from constants read out of the Swift sources.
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


live = read("Sources/GPApp/LiveAudio.swift")
controller = read("Sources/GPApp/FeedbackController.swift")
views = read("Sources/GPApp/FeedbackViews.swift")
canvas = read("Sources/GPApp/TabCanvasView.swift")

# --- 1. Anchors: take recording -------------------------------------
for anchor, message in [
    ("final class TakeRecorder", "TakeRecorder missing"),
    ("takeRecorderBox.current()?.write(\n                di: mono, wetL: inL, wetR: inR",
     "DI+wet tap in duplex monitor missing"),
    ('"DI.wav"', "DI file missing"),
    ('"Wet.wav"', "wet file missing"),
    ("func setPunchActive", "punch gate missing"),
    ("punchSegments.append", "punch segment recording missing"),
    ("func updateTakeTransport", "transport punch feed missing"),
    ("InstPro Takes", "take directory missing"),
    ("func playTake(wet:", "take playback missing"),
]:
    check(anchor in live, message)
check(live.count("updateTakeTransport") >= 1
      and controller.count("updateTakeTransport") >= 3,
      "punch transport not forwarded on tick/finish/stop")
check("TakePanel(store: store, live: live)" in views,
      "TakePanel not in follow panel")
check("diPeaks" in live and "TakeWaveform" in views,
      "take waveform peaks missing")

# --- 1b. Anchors: calibration ---------------------------------------
for anchor, message in [
    ("kAudioDevicePropertyLatency", "device latency readback missing"),
    ("kAudioStreamPropertyLatency", "stream latency readback missing"),
    ("func latencyEstimate()", "latency estimate missing"),
    ("func beginLevelCapture()", "level capture missing"),
    ("suggestedInputGain", "gain suggestion missing"),
]:
    check(anchor in live, message)
check("func applyCalibration" in controller,
      "applyCalibration missing")
check("feedbackCalibration" in controller,
      "calibration persistence missing")
check("CalibrationPanel(store: store, live: live)" in views,
      "CalibrationPanel not in follow panel")

# --- 1c. Anchors: dirty rows ----------------------------------------
check(canvas.count("rowVerdictVersion(") == 2,
      "both tile and row inputs must use rowVerdictVersion")
check("feedbackVersion: store.feedback.verdictVersion" not in canvas,
      "global verdictVersion still feeds canvas inputs")
check(controller.count("markVerdictsDirty(") >= 10,
      "verdict change sites not all dirty-marked")
check("verdictVersion += 1" in controller
      and controller.count("verdictVersion += 1") == 1,
      "verdictVersion must bump only inside markVerdictsDirty")
check("eventMeasures[event.id]" in controller,
      "event->measures map missing")

# --- 2. Mirrors ------------------------------------------------------
# Constants read from Swift so drift fails the check.
bucket = int(re.search(r"peakBucketFrames = ([\d_]+)", live)
             .group(1).replace("_", ""))
check(bucket == 1024, f"peak bucket drifted: {bucket}")
target_db = float(re.search(r"pow\(10, \((-?\d+) - peak\) / 20\)",
                            live).group(1))
check(target_db == -18, f"level target drifted: {target_db}")
allowance = float(re.search(
    r"inputMs \+ bufferMs \+ (\d+)\)", live).group(1))
global_mult = int(re.search(r"verdictGlobalGeneration &\* ([\d_]+)",
                            controller).group(1).replace("_", ""))


def punch_simulation(ticks, punch_in, punch_out, frames_per_tick):
    """Mirror TakeRecorder + updateTakeTransport: gate open only
    while playing inside [in, out); silence otherwise; segments
    stamped in take frames."""
    total = 0
    active = False
    segment_start = None
    segments = []
    audible = 0
    for quarter, playing in ticks:
        open_now = playing and punch_in <= quarter < punch_out
        if open_now != active:
            active = open_now
            if active:
                segment_start = total
            elif segment_start is not None:
                if total > segment_start:
                    segments.append((segment_start, total - 1))
                segment_start = None
        total += frames_per_tick
        if active:
            audible += frames_per_tick
    if active and segment_start is not None and total > segment_start:
        segments.append((segment_start, total - 1))
    return total, audible, segments


# Two loop passes over punch region [4, 12), 1 quarter per tick,
# 100 frames per tick; transport runs 0..16 then wraps to 4.
ticks = [(q, True) for q in range(0, 16)] + \
        [(q, True) for q in range(4, 16)] + [(16, False)]
total, audible, segments = punch_simulation(ticks, 4, 12, 100)
check(total == 2900, f"take timeline shifted: {total}")
check(audible == 1600, f"punch audible frames wrong: {audible}")
check(segments == [(400, 1199), (1600, 2399)],
      f"punch segments wrong: {segments}")
print(f"punch: total={total} audible={audible} segments={segments}")

# Gain suggestion: peak -24 dBFS at gain 1 -> x2 (+6 dB) hits
# -18 exactly; peak -6 -> x0.25; clamp at fader max 2.
def suggested_gain(current, peak_db):
    return min(2.0, max(0.0, current * 10 ** ((target_db - peak_db) / 20)))


check(abs(suggested_gain(1.0, -24) - 1.9953) < 1e-3,
      "gain -24 wrong")
check(abs(suggested_gain(1.0, -6) - 0.2512) < 1e-3, "gain -6 wrong")
check(suggested_gain(1.5, -40) == 2.0, "gain clamp wrong")
print(f"gain: -24dB->{suggested_gain(1.0, -24):.2f} "
      f"-6dB->{suggested_gain(1.0, -6):.3f} clamp ok")

# Latency: input 3.0 + buffer 5.33 (256/48k) + allowance,
# clamped to the 0...120 slider range.
def suggested_compensation(input_ms, buffer_ms):
    return min(120.0, max(0.0, input_ms + buffer_ms + allowance))


comp = suggested_compensation(3.0, 256 / 48000 * 1000)
check(abs(comp - 18.33) < 0.01, f"compensation wrong: {comp}")
check(suggested_compensation(200, 10) == 120, "comp clamp wrong")
print(f"latency: suggested compensation {comp:.2f} ms "
      f"(allowance {allowance:.0f} ms)")

# Dirty rows: rows are measure ranges; a verdict in measure 5
# must change only its row; highlight moving 5 -> 9 dirties
# both; global reset dirties all; versions only grow.
class DirtyRows:
    def __init__(self):
        self.measure_versions = {}
        self.global_gen = 0
        self.last_next = None

    def row_version(self, measures):
        return self.global_gen * global_mult + sum(
            self.measure_versions.get(m, 0) for m in measures)

    def mark(self, measures, next_measure):
        if measures is None:
            self.global_gen += 1
        else:
            dirty = set(measures)
            if self.last_next is not None:
                dirty.add(self.last_next)
            if next_measure is not None:
                dirty.add(next_measure)
            for m in dirty:
                self.measure_versions[m] = \
                    self.measure_versions.get(m, 0) + 1
        self.last_next = next_measure


rows = [range(0, 4), range(4, 8), range(8, 12)]
dirty = DirtyRows()
before = [dirty.row_version(r) for r in rows]
dirty.mark({5}, next_measure=6)  # verdict + highlight in row 1
after = [dirty.row_version(r) for r in rows]
check(after[0] == before[0] and after[2] == before[2]
      and after[1] > before[1],
      f"verdict dirtied wrong rows: {before} -> {after}")
before = after
dirty.mark({7}, next_measure=8)  # highlight crosses into row 2
after = [dirty.row_version(r) for r in rows]
check(after[0] == before[0] and after[1] > before[1]
      and after[2] > before[2],
      f"highlight move must dirty both rows: {before} -> {after}")
before = after
dirty.mark(None, next_measure=0)  # session reset
after = [dirty.row_version(r) for r in rows]
check(all(a > b for a, b in zip(after, before)),
      f"global reset must dirty all rows: {before} -> {after}")
print(f"dirty rows: versions {after} (only touched rows change)")

if errors:
    print("\nFAILED:")
    for error in errors:
        print(" -", error)
    sys.exit(1)
print("\nAll Top3 checks passed.")
