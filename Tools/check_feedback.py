#!/usr/bin/env python3
"""Self-check for note feedback (no Swift toolchain assumed).

Two layers, mirroring Tools/check_top5.py:
1. Static invariants: the feedback files exist and are wired into
   playback, the score canvas, the fretboard, the practice panel and
   localization; the real channel-selection code is present.
2. Algorithm mirrors: YIN pitch tracking (accuracy + latency,
   including bass B1), chord multi-pitch detection, onset detection
   and the judge state machine are re-derived here from the constants
   read out of the Swift sources, so drift fails the check. Synthetic
   guitar-like tones plus the bundled real samples (via ffmpeg when
   available) are the test signals.
"""
import re
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def read(rel):
    return (ROOT / rel).read_text()


# --- 1. Files and wiring -------------------------------------------------
for rel in ["Sources/GPCore/PitchTracking.swift",
            "Sources/GPCore/NoteJudge.swift",
            "Sources/GPApp/FeedbackController.swift",
            "Sources/GPApp/FeedbackViews.swift"]:
    check((ROOT / rel).exists(), f"{rel} missing")

tracking = read("Sources/GPCore/PitchTracking.swift")
judge = read("Sources/GPCore/NoteJudge.swift")
controller = read("Sources/GPApp/FeedbackController.swift")
views = read("Sources/GPApp/FeedbackViews.swift")
live = read("Sources/GPApp/LiveAudio.swift")
store = read("Sources/GPApp/DocumentStore.swift")
content = read("Sources/GPApp/ContentView.swift")
canvas = read("Sources/GPApp/TabCanvasView.swift")
fingerboard = read("Sources/GPApp/FingerboardView.swift")
panels = read("Sources/GPApp/Panels.swift")
localization = read("Sources/GPApp/Localization.swift")
info = read("Info.plist")

wiring = [
    (live, "channelMap", "input channel selection not applied"),
    (live, "selectableInputChannels", "channel picker range missing"),
    (live, "setBufferFrameSize", "macOS small I/O buffer missing"),
    (live, "setPreferredIOBufferDuration", "iOS small I/O buffer missing"),
    (live, "onPitchFrame", "pitch frames not forwarded"),
    (live, "liveInputDeviceName", "device choice not remembered"),
    (tracking, "lastChordPitches", "chord result flicker guard missing"),
    (store, "feedback.sessionWillStart", "sessions not started on play"),
    (store, "pauseForFeedbackWait", "wait-mode pause missing"),
    (store, "feedback.playbackFinished", "settlement on finish missing"),
    (store, "audible.remove(selectedTrackIndex)",
     "mute-my-track not applied"),
    (controller, "blockingEvent", "wait mode does not block"),
    (controller, "feedbackBestScores", "best score not persisted"),
    (controller, "currentHash", "best score not keyed by song hash"),
    (canvas, "feedback.verdict(", "score verdict colours missing"),
    (canvas, "rowVerdictVersion", "dirty-row verdict version missing"),
    (canvas, "isNextEvent", "expected-note highlight missing"),
    (fingerboard, "feedback.expectedNotes",
     "fretboard expected ring missing"),
    (content, "FollowPanel(store: store, live: store.live)",
     "follow-along tab missing"),
    (content, "FeedbackHUD(store: store)", "feedback HUD missing"),
    (content, "FeedbackSettlementView", "settlement sheet missing"),
    (info, "note feedback", "mic permission text lacks feedback"),
]
for text, token, message in wiring:
    check(token in text, message)

for key in ["feedbackTitle", "waitMode", "muteMyTrack", "accuracy",
            "settlementTitle", "bestScore", "micPermissionHint",
            "timingEarly", "timingLate", "waitingForNote"]:
    check(f"case" in localization and key in localization,
          f"localization key {key} missing")
    check(f".{key}:" in localization,
          f"localization table entry {key} missing")


# --- 2. Constants read from Swift (drift detection) ----------------------
def swift_const(source, name):
    match = re.search(rf"{name} = ([0-9.]+)", source)
    check(match is not None, f"constant {name} not found in Swift")
    return float(match.group(1)) if match else 0.0


DEC_TARGET = swift_const(tracking, "decimationTargetRate")
FIR_TAPS = int(swift_const(tracking, "firTaps"))
FIR_CUTOFF = swift_const(tracking, "firCutoffFactor")
HOP = int(swift_const(tracking, "hopDecimatedSamples"))
FAST_WIN = int(swift_const(tracking, "fastWindow"))
FAST_INT = int(swift_const(tracking, "fastIntegration"))
FAST_FMIN = swift_const(tracking, "fastMinFrequency")
SLOW_WIN = int(swift_const(tracking, "slowWindow"))
SLOW_INT = int(swift_const(tracking, "slowIntegration"))
SLOW_FMIN = swift_const(tracking, "slowMinFrequency")
FMAX = swift_const(tracking, "maxFrequency")
YIN_THRESH = swift_const(tracking, "yinThreshold")
YIN_REJECT = swift_const(tracking, "yinRejectCmndf")
GRID_LO = int(swift_const(tracking, "chordGridLowMidi"))
GRID_HI = int(swift_const(tracking, "chordGridHighMidi"))
CAND_HI = int(swift_const(tracking, "chordCandidateHighMidi"))
CHORD_MAX = int(swift_const(tracking, "chordMaxNotes"))
CHORD_STOP_ABS = swift_const(tracking, "chordStopAbsolute")
CHORD_STOP_REL = swift_const(tracking, "chordStopRelative")

SR = 48000
DEC = max(1, round(SR / DEC_TARGET))
DSR = SR / DEC


def fir_coeffs(factor=DEC):
    cutoff = FIR_CUTOFF / factor
    n = np.arange(FIR_TAPS)
    offset = n - (FIR_TAPS - 1) / 2
    sinc = np.sinc(2 * cutoff * offset)
    hamming = 0.54 - 0.46 * np.cos(2 * np.pi * n / (FIR_TAPS - 1))
    h = 2 * cutoff * sinc * hamming
    return h / h.sum()


FIR = fir_coeffs()


def decimate_tail(raw, output_count):
    """Mirror of PitchTracker.decimatedTail (centered FIR)."""
    needed = output_count * DEC
    assert len(raw) >= needed
    start = len(raw) - needed
    if DEC == 1:
        return raw[start:].copy()
    padded = np.concatenate([np.zeros(FIR_TAPS), raw,
                             np.zeros(FIR_TAPS)])
    conv = np.convolve(padded, FIR, mode="same")[FIR_TAPS:-FIR_TAPS]
    return conv[start:start + needed:DEC].copy()


def decimate(raw):
    padded = np.concatenate([np.zeros(FIR_TAPS), raw,
                             np.zeros(FIR_TAPS)])
    conv = np.convolve(padded, FIR, mode="same")[FIR_TAPS:-FIR_TAPS]
    return conv[::DEC]


def yin(x, sr, fmin, fmax, integration):
    """Mirror of PitchTracker.yin (anchored fixed integration)."""
    count = len(x)
    max_lag = min(int(sr / fmin), count - integration)
    min_lag = max(2, int(sr / fmax))
    if max_lag <= min_lag or integration <= 64:
        return None
    ref = x[count - integration:]
    d = np.zeros(max_lag + 1)
    for lag in range(1, max_lag + 1):
        seg = x[count - lag - integration:count - lag]
        d[lag] = np.sum((seg - ref) ** 2)
    cmndf = np.ones(max_lag + 1)
    running = np.cumsum(d[1:])
    cmndf[1:] = np.where(running > 1e-12,
                         d[1:] * np.arange(1, max_lag + 1)
                         / np.maximum(running, 1e-12), 1)
    chosen = None
    lag = min_lag
    while lag <= max_lag:
        if cmndf[lag] < YIN_THRESH:
            while lag + 1 <= max_lag and cmndf[lag + 1] < cmndf[lag]:
                lag += 1
            chosen = lag
            break
        lag += 1
    if chosen is None:
        best = int(np.argmin(cmndf[min_lag:])) + min_lag
        if cmndf[best] > YIN_REJECT:
            return None
        chosen = best
    shift = 0.0
    if 0 < chosen < max_lag:
        a, b, c = cmndf[chosen - 1], cmndf[chosen], cmndf[chosen + 1]
        den = a - 2 * b + c
        if abs(den) > 1e-12:
            shift = 0.5 * (a - c) / den
    freq = sr / (chosen + shift)
    return freq, max(0.0, min(1.0, 1 - cmndf[chosen]))


def midi_freq(m):
    return 440 * 2 ** ((m - 69) / 12)


def synth(freq, dur=0.6, seed=1, noise=0.003, decay=2.2):
    rng = np.random.default_rng(seed)
    t = np.arange(int(SR * dur)) / SR
    y = np.zeros_like(t)
    for i, amp in enumerate([1, 0.55, 0.32, 0.18, 0.1, 0.05]):
        y += amp * np.sin(2 * np.pi * freq * (i + 1) * t + 0.3 * i) \
            * np.exp(-decay * (1 + 0.35 * i) * t)
    y *= np.minimum(1, t / 0.004)
    return y * 0.5 + rng.normal(0, noise, len(t))


# YIN accuracy across B1..E6 (slow window) and E2..E6 (fast window).
for name, win, integ, fmin, lo in [
        ("fast", FAST_WIN, FAST_INT, FAST_FMIN, 40),
        ("slow", SLOW_WIN, SLOW_INT, SLOW_FMIN, 23)]:
    worst = 0.0
    misses = []
    for m in range(lo, 89):
        f = midi_freq(m)
        dec = decimate(synth(f, seed=m))
        start = int(0.06 * DSR)
        res = yin(dec[start:start + win], DSR, fmin, FMAX, integ)
        if res is None:
            misses.append(m)
            continue
        cents = abs(1200 * np.log2(res[0] / f))
        worst = max(worst, cents)
        if cents > 50:
            misses.append((m, round(cents)))
    print(f"YIN {name}: worst {worst:.1f} cents, misses {misses}")
    check(not misses, f"YIN {name} misses: {misses}")
    check(worst <= 25, f"YIN {name} worst error {worst:.1f} cents")


# Streaming latency: first frame (hop = HOP decimated samples) whose
# primary pitch is within 50 cents at confidence >= 0.6, mirroring
# the tracker's fast/slow selection with an expected-pitch hint.
def first_detection_latency(midi, hint=True):
    f = midi_freq(midi)
    raw = np.concatenate([np.zeros(int(0.2 * SR)), synth(f, seed=midi)])
    onset_raw = int(0.2 * SR)
    hop_raw = HOP * DEC
    end = onset_raw
    hop_index = 0
    while end < len(raw):
        end += hop_raw
        hop_index += 1
        if end < SLOW_WIN * DEC:
            continue
        dec = decimate_tail(raw[:end], SLOW_WIN)
        fast = yin(dec[-FAST_WIN:], DSR, FAST_FMIN, FMAX, FAST_INT)
        primary = fast
        expects_low = hint and midi < 55
        needs_slow = (fast is None or fast[1] < 0.75
                      or (69 + 12 * np.log2(fast[0] / 440) < 55
                          if fast else False)
                      or expects_low)
        if needs_slow:  # every hop (see PitchTracker: alternate
            # hops made half the low-string frames empty)
            smin, smax = SLOW_FMIN, FMAX
            if hint:
                smin = max(SLOW_FMIN, midi_freq(midi) * 0.89)
                smax = min(FMAX, midi_freq(midi) * 1.12)
            slow = yin(dec, DSR, smin, smax, SLOW_INT)
            if slow:
                # Mirror of PitchTracker.selectPrimary.
                if fast is None:
                    primary = slow
                else:
                    fm = 69 + 12 * np.log2(fast[0] / 440)
                    sm = 69 + 12 * np.log2(slow[0] / 440)
                    if abs(sm - (fm - 12)) < 0.6 and slow[1] >= 0.70:
                        primary = slow
                    elif abs(sm - fm) < 0.6:
                        primary = slow if sm < 55 else fast
                    elif slow[1] > fast[1] + 0.08:
                        primary = slow
        if primary and primary[1] >= 0.6 and \
                abs(1200 * np.log2(primary[0] / f)) <= 50:
            return (end - onset_raw) / SR * 1000
    return None


latency_budget = {23: 75, 28: 60, 33: 50, 40: 40, 52: 35, 64: 25,
                  76: 20, 88: 20}
for midi, budget in latency_budget.items():
    latency = first_detection_latency(midi)
    print(f"latency midi {midi} ({midi_freq(midi):.1f} Hz): "
          f"{latency if latency is None else round(latency, 1)} ms "
          f"(budget {budget})")
    check(latency is not None and latency <= budget,
          f"latency midi {midi}: {latency} ms over budget {budget}")


# Chord multi-pitch: greedy harmonic-template subtraction mirror.
# Goertzel magnitude == Hann-windowed DFT magnitude at the exact
# frequency, computed vectorized here.
OFFSETS = [0, 12, 19, 24]
WEIGHTS = [1.0, 0.55, 0.32, 0.18]
HANN = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(SLOW_WIN)
                          / (SLOW_WIN - 1))


def chord_pitches(dec):
    n = len(dec)
    bin_hz = DSR / n
    t = np.arange(n)
    residual = {}
    for m in range(GRID_LO, GRID_HI + 1):
        kernel = np.exp(-2j * np.pi * midi_freq(m) * t / DSR)
        residual[m] = abs(np.sum(dec * HANN * kernel)) / (n / 4)
    chosen = []
    first = 0.0
    for _ in range(CHORD_MAX):
        best, best_sal = None, 0.0
        for m in range(GRID_LO, CAND_HI + 1):
            if any(abs(m - c) <= 1 for c, _ in chosen):
                continue
            sal = sum(WEIGHTS[h] * residual.get(m + OFFSETS[h], 0)
                      for h in range(4))
            if sal > best_sal:
                best, best_sal = m, sal
        if best is None:
            break
        if not chosen:
            first = best_sal
        if best_sal < max(CHORD_STOP_ABS, CHORD_STOP_REL * first):
            break
        chosen.append((best, min(1.0, best_sal / first)))
        fundamental = residual[best]
        for h in range(4):
            key = best + OFFSETS[h]
            amplitude = WEIGHTS[h] * fundamental
            key_freq = midi_freq(key)
            for delta in range(-3, 4):
                neighbor = key + delta
                if neighbor not in residual:
                    continue
                ratio = abs(midi_freq(neighbor) - key_freq) / bin_hz
                leakage = 1 / (1 + (ratio / 0.9) ** 2) \
                    if ratio < 3 else 0.02
                residual[neighbor] = max(
                    0.0, residual[neighbor] - amplitude * leakage)
    return sorted(chosen)


chord_tests = [[40, 47, 52, 56, 59, 64], [45, 52, 57, 61, 64],
               [43, 50, 55, 59, 62, 67], [40, 52], [52, 59, 64],
               [38, 45, 50, 54], [47, 54, 59, 63],
               [36, 43, 48, 52, 55], [40, 47], [45, 52, 57],
               [28, 35, 40], [23, 30, 35], [40, 45, 50, 55, 59, 64]]
total = hit = 0
for chord in chord_tests:
    raw = sum(synth(midi_freq(m), seed=m) for m in chord) \
        / len(chord) * 1.6
    dec = decimate(raw)
    start = int(0.05 * DSR)
    got = [m for m, _ in chord_pitches(dec[start:start + SLOW_WIN])]
    found = sum(1 for m in chord if m in got)
    total += len(chord)
    hit += found
    check(found >= len(chord) - 1,
          f"chord {chord} detected {got}")
print(f"chord recall (synthetic): {hit}/{total}")
check(hit / total >= 0.9, f"chord recall {hit}/{total} below 90%")

for midi in [40, 52, 64, 76]:
    dec = decimate(synth(midi_freq(midi), seed=midi))
    start = int(0.05 * DSR)
    got = chord_pitches(dec[start:start + SLOW_WIN])
    check([m for m, _ in got] == [midi],
          f"single {midi} chord false positives: {got}")

# Onset detection mirror (energy ratio + refractory).
def onsets(raw):
    hop_raw = HOP * DEC
    trailing = prev = 0.0
    last = -1.0
    found = []
    gate = 0.004
    for i in range(0, len(raw) - hop_raw, hop_raw):
        seg = raw[i:i + hop_raw]
        rms = float(np.sqrt(np.mean(seg ** 2)))
        t = (i + hop_raw) / SR
        if rms > max(gate * 2.5, trailing * 2.0) \
                and rms > prev * 1.15 and t - last > 0.07:
            found.append(t)
            last = t
        else:
            trailing += (rms - trailing) * 0.08
        prev = rms
    return found


raw = np.zeros(int(1.5 * SR))
for at, midi in [(0.2, 40), (0.6, 45), (1.0, 52)]:
    note = synth(midi_freq(midi), dur=0.35, seed=midi)
    start = int(at * SR)
    raw[start:start + len(note)] += note
found = onsets(raw)
print(f"onsets: {[round(t, 3) for t in found]}")
check(len(found) == 3 and all(abs(t - e) < 0.04
                              for t, e in zip(found, [0.2, 0.6, 1.0])),
      f"onset detection off: {found}")

# Real bundled samples (skipped without ffmpeg).
if shutil.which("ffmpeg"):
    def load_sample(kind, root):
        path = ROOT / f"Resources/Samples/{kind}/{root}_0.flac"
        if not path.exists():
            return None
        out = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", str(path), "-ac", "1",
             "-ar", str(SR), "-f", "f32le", "-"],
            capture_output=True).stdout
        return np.frombuffer(out, dtype=np.float32).astype(np.float64)

    for kind, roots in [("acoustic", [40, 52, 64]),
                        ("clean", [40, 52, 64]),
                        ("bass", [28, 38])]:
        for root in roots:
            raw = load_sample(kind, root)
            if raw is None:
                continue
            onset = int(np.argmax(np.abs(raw)
                                  > 0.08 * np.max(np.abs(raw))))
            dec = decimate(raw)
            start = onset // DEC + int(0.04 * DSR)
            res = yin(dec[start:start + SLOW_WIN], DSR, SLOW_FMIN,
                      FMAX, SLOW_INT)
            cents = None if res is None else \
                1200 * np.log2(res[0] / midi_freq(root))
            print(f"sample {kind}/{root}: "
                  f"{None if cents is None else round(cents, 1)} cents")
            check(cents is not None and abs(cents) <= 50,
                  f"sample {kind}/{root} pitch off: {cents}")

    # Strummed real chord: accumulate chord pitches across frames
    # inside a 250 ms window, as the judge does.
    parts = []
    for i, midi in enumerate([40, 47, 52, 56, 59, 64]):
        avail = sorted(int(p.name.split("_")[0]) for p in
                       (ROOT / "Resources/Samples/acoustic")
                       .glob("*_0.flac"))
        base = min(avail, key=lambda a: abs(a - midi))
        raw = load_sample("acoustic", base)
        ratio = 2 ** ((midi - base) / 12)
        t = np.arange(0, len(raw) / ratio) * ratio
        parts.append((i, np.interp(t, np.arange(len(raw)), raw)))
    length = max(len(x) + i * 576 for i, x in parts)
    mix = np.zeros(length)
    for i, x in parts:
        mix[i * 576:i * 576 + len(x)] += x * 0.5
    dec = decimate(mix)
    union = set()
    for start_ms in range(60, 300, 20):
        start = int(start_ms / 1000 * DSR)
        window = dec[start:start + SLOW_WIN]
        if len(window) == SLOW_WIN:
            union |= {m for m, c in chord_pitches(window) if c >= 0.22}
    found = [m for m in [40, 47, 52, 56, 59, 64] if m in union]
    print(f"real strummed Em accumulated: {sorted(union)} "
          f"hit {len(found)}/6")
    check(len(found) >= 4,
          f"real strummed chord recall too low: {sorted(union)}")
else:
    print("ffmpeg not available: real-sample checks skipped")


# --- 3. Judge state machine mirror ---------------------------------------
# Transcribed from NoteJudge.swift JudgeEngine (config defaults read
# from the Swift source).
TOL = swift_const(judge, "toleranceSemitones")
WIN_FRAC = swift_const(judge, "windowFraction")
ONTIME_FRAC = swift_const(judge, "onTimeFraction")
PARTIAL_THRESH = swift_const(judge, "partialThreshold")
MIN_CONF = swift_const(judge, "minPrimaryConfidence")
MIN_CHORD_CONF = swift_const(judge, "minChordConfidence")


class Event:
    def __init__(self, eid, quarter, duration, pitches, measure=0):
        self.id, self.quarter = eid, quarter
        self.duration, self.pitches = duration, pitches
        self.measure = measure
        self.half = min(0.45, max(0.12, WIN_FRAC * min(duration, 1.0)))

    @property
    def start(self):
        return self.quarter - self.half

    @property
    def end(self):
        return self.quarter + self.half


class Judge:
    def __init__(self, events):
        # neighbour window clamping, as in the extractor
        for i, e in enumerate(events):
            if i > 0:
                e.half = min(e.half, 0.45 * (e.quarter
                                             - events[i - 1].quarter))
            if i + 1 < len(events):
                e.half = min(e.half, 0.45 * (events[i + 1].quarter
                                             - e.quarter))
            e.half = max(0.08, e.half)
        self.events = events
        self.verdicts = {}
        self.matched = {}
        self.wrong = {}
        self.first_offset = {}
        self.detected_history = []

    def verdict(self, eid):
        return self.verdicts.get(eid, ("pending",))

    def timing(self, event, offset):
        band = max(0.06, ONTIME_FRAC * min(event.duration, 1.0))
        return "early" if offset < -band else \
            "late" if offset > band else "onTime"

    def finalize(self, event):
        matched = self.matched.get(event.id, set())
        frac = len(matched) / len(event.pitches)
        if frac >= 1:
            self.verdicts[event.id] = (
                "correct", self.timing(
                    event, self.first_offset.get(event.id, 0)), False)
        elif frac >= PARTIAL_THRESH and matched:
            self.verdicts[event.id] = (
                "correct", self.timing(
                    event, self.first_offset.get(event.id, 0)), True)
        elif event.id in self.wrong:
            self.verdicts[event.id] = ("wrong", self.wrong[event.id])
        else:
            self.verdicts[event.id] = ("missed",)

    def advance(self, quarter, protecting=None):
        for e in self.events:
            if self.verdict(e.id)[0] == "pending" \
                    and e.id != protecting and e.end < quarter:
                self.finalize(e)

    def ingest(self, primary, chord, onset, quarter, waiting=None):
        detected = set()
        primary_midi = None
        if primary and primary[1] >= MIN_CONF:
            primary_midi = primary[0]
            detected.add(round(primary_midi))
        for midi, conf in chord:
            if conf >= MIN_CHORD_CONF:
                detected.add(midi)
        recently = set().union(*self.detected_history) \
            if self.detected_history else set()
        try:
            if not detected and primary_midi is None:
                return "none"
            candidates = [e for e in self.events
                          if self.verdict(e.id)[0] == "pending"
                          and ((e.start <= quarter <= e.end)
                               or e.id == waiting)]
            if not candidates:
                return "none"
            event = candidates[0]
            fresh = detected if onset else detected - recently
            result = "none"
            if fresh:
                matched = self.matched.setdefault(event.id, set())
                any_hit = False
                for pitch in event.pitches:
                    hit = any(t in fresh or t + 12 in fresh
                              or t - 12 in fresh
                              or (primary_midi is not None and any(
                                  abs(primary_midi - (t + s)) <= TOL
                                  for s in (0, 12, -12)))
                              for t in [pitch])
                    if hit:
                        matched.add(pitch)
                        any_hit = True
                if any_hit:
                    self.first_offset.setdefault(
                        event.id,
                        0 if waiting == event.id
                        else quarter - event.quarter)
                    result = "matched"
                    if len(matched) >= len(event.pitches):
                        self.finalize(event)
                        return "completed"
            if onset and primary_midi is not None:
                rounded = round(primary_midi)
                matches = any(abs(primary_midi - (p + s)) <= TOL
                              for p in event.pitches
                              for s in (0, 12, -12, 19, 24))
                if rounded not in recently and not matches:
                    self.wrong.setdefault(event.id, rounded)
                    return "wrongPitch"
            return result
        finally:
            self.detected_history.append(detected)
            self.detected_history = self.detected_history[-3:]


def scenario(name, events, script, expected):
    judge = Judge(events)
    for step in script:
        if step[0] == "advance":
            judge.advance(step[1])
        elif step[0] == "skip":
            judge.verdicts[step[1]] = ("missed",)
        else:
            _, primary, chord, onset, quarter = step[:5]
            waiting = step[5] if len(step) > 5 else None
            judge.ingest(primary, chord, onset, quarter, waiting)
    got = {e.id: judge.verdict(e.id) for e in events}
    ok = all(got[k][0] == v[0] and (len(v) < 2 or got[k][1] == v[1])
             for k, v in expected.items())
    print(f"judge {name}: {got}")
    check(ok, f"judge scenario {name}: got {got}, want {expected}")


# On-time single note, then early, then late.
scenario("timing",
         [Event("a", 0, 1, [40]), Event("b", 1, 1, [45]),
          Event("c", 2, 1, [50])],
         [("ingest", (40.1, 0.9), [], True, 0.02),
          ("ingest", (45.0, 0.9), [], True, 0.75),
          ("ingest", (50.0, 0.9), [], True, 2.3)],
         {"a": ("correct", "onTime"), "b": ("correct", "early"),
          "c": ("correct", "late")})
# Wrong pitch, then recover inside the window.
scenario("wrong-recover", [Event("a", 0, 1, [40])],
         [("ingest", (43.0, 0.9), [], True, -0.05),
          ("ingest", (40.0, 0.9), [], True, 0.1)],
         {"a": ("correct", "onTime")})
# Wrong pitch only -> wrong; silence -> missed.
scenario("wrong-missed",
         [Event("a", 0, 1, [40]), Event("b", 1, 1, [45])],
         [("ingest", (43.0, 0.9), [], True, 0.0),
          ("advance", 2.0)],
         {"a": ("wrong", 43), "b": ("missed",)})
# Chord accumulation across frames (strum) -> correct.
scenario("chord-accumulate", [Event("a", 0, 1, [40, 47, 52, 56])],
         [("ingest", (40.0, 0.9), [(40, 0.9), (47, 0.6)], True, 0.0),
          ("ingest", (52.0, 0.8), [(52, 0.8), (56, 0.5)], False, 0.08)],
         {"a": ("correct", "onTime")})
# Half the chord -> partial at window close.
scenario("chord-partial", [Event("a", 0, 1, [40, 47, 52, 56])],
         [("ingest", (40.0, 0.9), [(40, 0.9), (52, 0.7)], True, 0.0),
          ("advance", 1.0)],
         {"a": ("correct", "onTime")})
# Sustained pitch must not satisfy a repeated note without onset.
scenario("sustain-no-retrigger",
         [Event("a", 0, 1, [40]), Event("b", 1, 1, [40])],
         [("ingest", (40.0, 0.9), [], True, 0.0),
          ("ingest", (40.0, 0.9), [], False, 0.5),
          ("ingest", (40.0, 0.9), [], False, 1.0),
          ("advance", 2.0)],
         {"a": ("correct", "onTime"), "b": ("missed",)})
# Hammer-on: pitch change without onset counts.
scenario("hammer-on",
         [Event("a", 0, 0.5, [40]), Event("b", 0.5, 0.5, [42])],
         [("ingest", (40.0, 0.9), [], True, 0.0),
          ("ingest", (42.0, 0.85), [], False, 0.5)],
         {"a": ("correct", "onTime"), "b": ("correct", "onTime")})
# Octave-up detection counts (documented), fifth-up is wrong.
scenario("octave", [Event("a", 0, 1, [40])],
         [("ingest", (52.0, 0.9), [], True, 0.0)],
         {"a": ("correct", "onTime")})
scenario("fifth-wrong", [Event("a", 0, 1, [40])],
         [("ingest", (47.0, 0.9), [], True, 0.0),
          ("advance", 1.0)],
         {"a": ("wrong", 47)})
# Wait mode: wrong flash keeps waiting, correct completes; skip works.
scenario("wait", [Event("a", 0, 1, [40, 47])],
         [("ingest", (43.0, 0.9), [], True, 0.0, "a"),
          ("ingest", (40.0, 0.9), [(40, 0.9), (47, 0.7)], True, 0.0, "a")],
         {"a": ("correct", "onTime")})
scenario("wait-skip", [Event("a", 0, 1, [40])],
         [("skip", "a")], {"a": ("missed",)})
# Out-of-tune beyond 50 cents does not match.
scenario("out-of-tune", [Event("a", 0, 1, [40])],
         [("ingest", (40.6, 0.9), [], True, 0.0),
          ("advance", 1.0)],
         {"a": ("wrong", 41)})

print()
if errors:
    print(f"{len(errors)} ERROR(S):")
    for message in errors:
        print(f"  - {message}")
    sys.exit(1)
print("All feedback checks passed.")
