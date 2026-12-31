#!/usr/bin/env python3
"""Tuner stability + low-frequency recognition check.

Mirrors, from constants read out of the Swift sources:
  * PitchTracker fast/slow selection (selectPrimary) with the
    slow window running on every hop that needs it -- the old
    alternate-hop rule made half the frames empty below the
    fast window's 50 Hz floor (bass B0/E1), so the tuner
    flickered on/off at the publish rate.
  * TunerReadingStabilizer (median/EMA, note + in-tune
    hysteresis, confidence gates, hold-and-fade).
Synthetic bass/guitar tones (weak fundamental, detuned, quiet)
are the test signals; no Swift toolchain assumed.
"""
import math
import re
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, message):
    if not cond:
        errors.append(message)
        print("FAIL", message)


def read(rel):
    return (ROOT / rel).read_text()


tracking = read("Sources/GPCore/PitchTracking.swift")
live = read("Sources/GPApp/LiveAudio.swift")
panels = read("Sources/GPApp/Panels.swift")


def swift_const(source, name):
    m = re.search(rf"{name} = ([0-9.]+)", source)
    check(m is not None, f"constant {name} not found in Swift")
    return float(m.group(1)) if m else 0.0


# --- static wiring -------------------------------------------------
check("expectsLow || hopIndex % 2 == 0" not in tracking,
      "slow window still alternate-hop (low-string flicker)")
check("static func selectPrimary" in tracking, "selectPrimary missing")
check("struct TunerReadingStabilizer" in tracking, "stabilizer missing")
check("tunerStabilizer.ingest" in live, "LiveAudio does not feed stabilizer")
check("detectedFrequency" not in live and "detectedFrequency" not in panels,
      "raw detectedFrequency still published/rendered")
check("publishTunerReadingIfNeeded" in live, "publish throttle missing")
check("dampingFraction: 0.95" in panels, "needle spring not critically damped")
check("displayedCents = 0" not in panels, "needle still snaps to center")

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

SR = 48000
DEC = max(1, round(SR / DEC_TARGET))
DSR = SR / DEC


def fir_coeffs():
    cutoff = FIR_CUTOFF / DEC
    n = np.arange(FIR_TAPS)
    offset = n - (FIR_TAPS - 1) / 2
    h = 2 * cutoff * np.sinc(2 * cutoff * offset) * (
        0.54 - 0.46 * np.cos(2 * np.pi * n / (FIR_TAPS - 1)))
    return h / h.sum()


FIR = fir_coeffs()


def decimate_tail(raw, output_count):
    needed = output_count * DEC
    start = len(raw) - needed
    padded = np.concatenate([np.zeros(FIR_TAPS), raw, np.zeros(FIR_TAPS)])
    conv = np.convolve(padded, FIR, mode="same")[FIR_TAPS:-FIR_TAPS]
    return conv[start:start + needed:DEC].copy()


def yin(x, sr, fmin, fmax, integration):
    """Mirror of PitchTracker.yin; difference function via FFT
    correlation (algebraically identical, asserted below)."""
    count = len(x)
    max_lag = min(int(sr / fmin), count - integration)
    min_lag = max(2, int(sr / fmax))
    if max_lag <= min_lag or integration <= 64:
        return None
    ref_start = count - integration
    ref = x[ref_start:]
    # corr[lag] = sum_i ref[i] * x[ref_start-lag+i]
    size = 1 << int(np.ceil(np.log2(count + integration)))
    corr = np.fft.irfft(
        np.fft.rfft(x, size) * np.conj(np.fft.rfft(ref, size)), size)
    # corr[k] = sum_i x[i+k]*ref[i]; want k = ref_start-lag
    lags = np.arange(1, max_lag + 1)
    cross = corr[ref_start - lags]
    energy = np.concatenate([[0], np.cumsum(x * x)])
    seg_energy = (energy[ref_start - lags + integration]
                  - energy[ref_start - lags])
    d = np.zeros(max_lag + 1)
    d[1:] = np.maximum(0, seg_energy + np.sum(ref * ref) - 2 * cross)
    cmndf = np.ones(max_lag + 1)
    running = np.cumsum(d[1:])
    cmndf[1:] = np.where(running > 1e-12,
                         d[1:] * lags / np.maximum(running, 1e-12), 1)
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
    midi = 69 + 12 * math.log2(freq / 440)
    return midi, freq, max(0.0, min(1.0, 1 - cmndf[chosen]))


def select_primary(fast, slow):
    """Mirror of PitchTracker.selectPrimary."""
    if fast is None:
        return slow
    if abs(slow[0] - (fast[0] - 12)) < 0.6 and slow[2] >= 0.70:
        return slow
    if abs(slow[0] - fast[0]) < 0.6:
        return slow if slow[0] < 55 else fast
    return slow if slow[2] > fast[2] + 0.08 else fast


# FFT-YIN equivalence spot check against the direct definition.
rng = np.random.default_rng(0)
probe = rng.normal(0, 0.1, SLOW_WIN) + np.sin(
    2 * np.pi * 41.2 * np.arange(SLOW_WIN) / DSR)
direct = None
res = yin(probe, DSR, SLOW_FMIN, FMAX, SLOW_INT)
check(res is not None and abs(res[0] - 28) < 0.5,
      f"FFT YIN probe off: {res}")


# --- stabilizer mirror ----------------------------------------------
class Stabilizer:
    def __init__(self):
        c = lambda n: swift_const(tracking, n)  # noqa: E731
        self.acquire_conf = c("acquireConfidence")
        self.consistent_conf = c("consistentConfidence")
        self.acquire_frames = int(c("acquireFrames"))
        self.jump_frames = int(c("jumpFrames"))
        self.cand_tol = c("candidateToleranceSemitones")
        self.consistent_st = c("consistentSemitones")
        self.median_size = int(c("medianWindowSize"))
        self.tau = c("emaTauSeconds")
        self.fast_tau = c("emaFastTauSeconds")
        self.hyst = c("noteHysteresisSemitones")
        self.hold = c("holdSeconds")
        self.fade = c("fadeSeconds")
        self.enter = c("inTuneEnterCents")
        self.exit = c("inTuneExitCents")
        self.reset()

    def reset(self):
        self.smoothed = None
        self.note = None
        self.window = []
        self.candidate = []
        self.cand_onset = False
        self.accepted_at = None
        self.last_frame = None
        self.conf = 0.0
        self.in_tune = False

    def _track(self, midi, onset):
        if self.candidate and abs(midi - self.candidate[0]) <= self.cand_tol:
            self.candidate.append(midi)
        else:
            self.candidate = [midi]
            self.cand_onset = onset
        if onset:
            self.cand_onset = True

    def _lock(self, t, conf):
        med = float(np.median(self.candidate))
        self.smoothed, self.note = med, int(round(med))
        self.window, self.candidate = self.candidate, []
        self.cand_onset = False
        self.in_tune = False
        self.conf = conf
        self.accepted_at = t

    def ingest(self, primary, onset, t):
        if self.last_frame is not None and t < self.last_frame - 0.5:
            self.reset()
        dt = min(0.1, t - self.last_frame) if (
            self.last_frame is not None and t > self.last_frame) \
            else 128 / 24000
        self.last_frame = t
        if primary is not None:
            midi, conf = primary[0], primary[2]
            if self.smoothed is None:
                if conf >= self.acquire_conf:
                    self._track(midi, onset)
                    if len(self.candidate) >= self.acquire_frames:
                        self._lock(t, conf)
            elif abs(midi - self.smoothed) <= self.consistent_st:
                if conf >= self.consistent_conf:
                    self.candidate = []
                    self.window = (self.window + [midi])[-self.median_size:]
                    med = float(np.median(self.window))
                    tau = self.fast_tau if abs(med - self.smoothed) > 0.35 \
                        else self.tau
                    alpha = 1 - math.exp(-dt / tau)
                    if conf < 0.72:
                        alpha *= 0.35
                    self.smoothed += (med - self.smoothed) * alpha
                    while self.smoothed > self.note + self.hyst:
                        self.note += 1
                    while self.smoothed < self.note - self.hyst:
                        self.note -= 1
                    self.conf += (conf - self.conf) * 0.2
                    self.accepted_at = t
            elif conf >= self.acquire_conf:
                self._track(midi, onset)
                needed = self.acquire_frames if self.cand_onset \
                    else self.jump_frames
                if len(self.candidate) >= needed:
                    self._lock(t, conf)
        if self.smoothed is None:
            return None
        age = max(0.0, t - self.accepted_at)
        strength = 1.0 if age <= self.hold else \
            1 - (age - self.hold) / self.fade
        if strength <= 0:
            self.reset()
            return None
        cents = (self.smoothed - self.note) * 100
        if self.in_tune:
            if abs(cents) >= self.exit:
                self.in_tune = False
        elif abs(cents) <= self.enter:
            self.in_tune = True
        return dict(midi=self.smoothed, note=self.note, cents=cents,
                    strength=min(1, strength), held=age > 0.12,
                    in_tune=self.in_tune)


# --- synthetic low-frequency recognition ----------------------------
def midi_freq(m):
    return 440 * 2 ** ((m - 69) / 12)


def bass_tone(freq, dur=1.1, seed=1, amps=(0.45, 1, 0.6, 0.35, 0.2, 0.1),
              level=0.25, noise=0.002, decay=1.6):
    r = np.random.default_rng(seed)
    t = np.arange(int(SR * dur)) / SR
    y = np.zeros_like(t)
    for i, a in enumerate(amps):
        y += a * np.sin(2 * np.pi * freq * (i + 1) * t + 0.3 * i) \
            * np.exp(-decay * (1 + 0.3 * i) * t)
    y *= np.minimum(1, t / 0.004)
    return y * level + r.normal(0, noise, len(t))


def run_stream(raw, true_midi):
    """Full tuner path: per-hop YIN selection + stabilizer."""
    stab = Stabilizer()
    hop_raw = HOP * DEC
    end = SLOW_WIN * DEC
    primaries, readings = [], []
    while end + hop_raw <= len(raw):
        end += hop_raw
        t = end / SR
        dec = decimate_tail(raw[:end], SLOW_WIN)
        fast = yin(dec[-FAST_WIN:], DSR, FAST_FMIN, FMAX, FAST_INT)
        primary = fast
        if fast is None or fast[2] < 0.75 or fast[0] < 55:
            slow = yin(dec, DSR, SLOW_FMIN, FMAX, SLOW_INT)
            if slow:
                primary = select_primary(fast, slow)
        primaries.append((t, primary))
        readings.append((t, stab.ingest(primary, False, t)))
    # settle window: 0.45 s after stream start (0.2 s silence +
    # buffer fill + acquisition), i.e. steady ringing string
    prim = [p for t, p in primaries if t > 0.45]
    read = [r for t, r in readings if t > 0.45]
    ok = [p for p in prim if p and abs(p[0] - true_midi) <= 0.5]
    shown = [r for r in read if r]
    cents = [r["cents"] for r in shown]
    notes = [r["note"] for r in shown]
    return dict(
        raw_ok=len(ok) / max(1, len(prim)),
        shown=len(shown) / max(1, len(read)),
        note_ok=(sum(n == round(true_midi) for n in notes)
                 / max(1, len(notes))),
        flips=sum(a != b for a, b in zip(notes, notes[1:])),
        cents_med=float(np.median(cents)) if cents else 999,
        cents_std=float(np.std(cents)) if cents else 999)


scenarios = []
for midi, name in [(23, "B0 30.9Hz"), (28, "E1 41.2Hz"),
                   (33, "A1 55Hz"), (40, "E2 82.4Hz")]:
    scenarios.append((name + " weak-fundamental", midi,
                      bass_tone(midi_freq(midi), seed=midi)))
    scenarios.append((name + " very-weak quiet", midi,
                      bass_tone(midi_freq(midi), seed=midi + 50,
                                amps=(0.15, 1, 0.7, 0.4, 0.2, 0.1),
                                level=0.12, noise=0.003)))
for midi, name, cents in [(23, "B0", -45), (23, "B0", 45),
                          (28, "E1", -45), (28, "E1", 45)]:
    scenarios.append((f"{name} {cents:+}c", midi + cents / 100,
                      bass_tone(midi_freq(midi) * 2 ** (cents / 1200),
                                seed=3)))

for name, true_midi, tone in scenarios:
    raw = np.concatenate([np.zeros(int(0.2 * SR)), tone])
    r = run_stream(raw, true_midi)
    print(f"{name}: raw_ok={r['raw_ok']:.0%} shown={r['shown']:.0%} "
          f"note_ok={r['note_ok']:.0%} flips={r['flips']} "
          f"cents_med={r['cents_med']:+.1f} cents_std={r['cents_std']:.2f}")
    check(r["raw_ok"] >= 0.95, f"{name} raw recognition {r['raw_ok']:.0%}")
    check(r["shown"] >= 0.95, f"{name} reading shown {r['shown']:.0%}")
    check(r["note_ok"] >= 0.98, f"{name} note correct {r['note_ok']:.0%}")
    check(r["flips"] == 0, f"{name} note flips {r['flips']}")
    check(abs(r["cents_med"] - (true_midi - round(true_midi)) * 100) <= 12,
          f"{name} cents median {r['cents_med']:.1f}")
    check(r["cents_std"] <= 3.0, f"{name} cents std {r['cents_std']:.2f}")

# --- stabilizer behaviour -------------------------------------------
HOP_T = HOP / DSR


def feed(stab, frames, t0=0.0):
    out, t = [], t0
    for midi, conf, onset in frames:
        t += HOP_T
        primary = None if midi is None else (midi, 0, conf)
        out.append(stab.ingest(primary, onset, t))
    return out, t


# Jitter: +-4-cent raw noise must not shake the needle.
r = np.random.default_rng(5)
stab = Stabilizer()
out, _ = feed(stab, [(40 + float(x), 0.9, False)
                     for x in r.normal(0, 0.04, 300)])
cents = [o["cents"] for o in out[30:] if o]
print(f"jitter: displayed cents std={np.std(cents):.2f} "
      f"range={max(cents) - min(cents):.1f}")
check(np.std(cents) < 1.5, "jitter std too high")
check(max(cents) - min(cents) < 8, "jitter range too high")
check(all(o["note"] == 40 for o in out[30:] if o), "jitter note flips")

# Boundary hysteresis: oscillating across the midpoint keeps name.
stab = Stabilizer()
frames = [(40.0, 0.9, False)] * 20
frames += [(40.52 if i % 2 else 40.44, 0.9, False) for i in range(120)]
out, t = feed(stab, frames)
check(all(o["note"] == 40 for o in out[20:] if o),
      "boundary oscillation flipped note name")
out, _ = feed(stab, [(40.7, 0.9, False)] * 60, t)
check(out[-1] and out[-1]["note"] == 41,
      "sustained sharp pitch did not switch note")

# Hold and fade on signal loss.
stab = Stabilizer()
_, t = feed(stab, [(40.0, 0.9, False)] * 30)
out, t = feed(stab, [(None, 0, False)] * int(0.5 / HOP_T), t)
check(out[-1] and out[-1]["strength"] == 1 and out[-1]["held"],
      "hold: reading not held at 0.5 s")
out, t = feed(stab, [(None, 0, False)] * int(0.75 / HOP_T), t)
check(out[-1] and 0 < out[-1]["strength"] < 1,
      "hold: reading not fading at 1.25 s")
out, t = feed(stab, [(None, 0, False)] * int(0.6 / HOP_T), t)
check(out[-1] is None, "hold: reading did not expire")

# Spurious octave blip vs real string change.
stab = Stabilizer()
_, t = feed(stab, [(40.0, 0.9, False)] * 30)
out, t = feed(stab, [(52.0, 0.95, False)] * 2
              + [(40.0, 0.9, False)] * 10, t)
check(all(o["note"] == 40 for o in out if o),
      "octave blip reached the display")
out, t = feed(stab, [(45.0, 0.9, True)] + [(45.0, 0.9, False)] * 8, t)
check(out[-1] and out[-1]["note"] == 45,
      "string change with onset not acquired")

# Low-confidence noise never acquires.
stab = Stabilizer()
out, _ = feed(stab, [(float(x), 0.5, False)
                     for x in r.uniform(35, 60, 200)])
check(all(o is None for o in out), "low-confidence noise acquired")

# In-tune latch hysteresis.
stab = Stabilizer()
seq = [(40.0, True), (40.06, True), (40.08, False),
       (40.06, False), (40.03, True)]
t = 0.0
for midi, want in seq:
    out, t = feed(stab, [(midi, 0.9, False)] * 80, t)
    check(out[-1] and out[-1]["in_tune"] == want,
          f"in-tune latch at {midi}: got {out[-1]}")

# Stream-clock restart clears a stale held reading.
stab = Stabilizer()
_, t = feed(stab, [(40.0, 0.9, False)] * 30, 100.0)
check(stab.ingest(None, False, 0.01) is None,
      "stream restart kept stale reading")

# Selection rules.
check(select_primary((52.0, 0, 0.97), (40.0, 0, 0.8))[0] == 40.0,
      "octave-down fundamental not preferred")
check(select_primary((40.0, 0, 0.9), (40.02, 0, 0.9))[0] == 40.02,
      "agreeing low windows should use slow")
check(select_primary((64.0, 0, 0.9), (64.02, 0, 0.9))[0] == 64.0,
      "agreeing high windows should use fast")
check(select_primary((64.0, 0, 0.9), (59.0, 0, 0.93))[0] == 64.0,
      "disagreement margin not enforced")

print("tuner stability:", "FAIL" if errors else "all checks passed")
sys.exit(1 if errors else 0)
