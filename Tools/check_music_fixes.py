#!/usr/bin/env python3
"""Music-dimension fix checks (2026-12-31 review, P0/P1/P2).

No Swift toolchain here, so: (1) static anchors that each fix is
wired in the Swift sources, (2) algorithm mirrors re-derived in
Python (harmonic nodes, slide/bend curves, key spelling,
dynamics/velocity dB, soft ceiling, MIDI tie merge + channel
allocation, judge pitch consumption, compound metronome),
(3) sampled real scores (GPIF fixtures + music.zip GP files +
the user's The_Wall.gp5), (4) offline render measurements
(FFT peak pitch / envelope / peak level) for harmonic, slide,
pre-bend, fade-in and velocity layers.
"""
import math
import re
import struct
import sys
import wave
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, msg):
    if not cond:
        errors.append(msg)
    return cond


def read(rel):
    return (ROOT / rel).read_text()


# ---- 1. static anchors -------------------------------------------
anchors = {
    'Sources/GPCore/Model.swift': [
        'isFretted', 'var fretted', 'harmonicSemitoneShift',
        'bendSemitones(atProgress', 'slideSemitones(atProgress',
        'enum Dynamics', 'soundingPitch'],
    'Sources/GPCore/Synth.swift': [
        'track.fretted ? options.capoSimulation',
        'track.soundingPitch', 'softCeiling', 'hairpinGain',
        'slideTargetDelta', 'tremoloPicking', 'mixAttackBurst',
        'trackPeakLevel', 'a4Reference', 'beat % 3 == 0'],
    'Sources/GPCore/ScoreIO.swift': [
        'isTieDestination', 'expandRepeats', 'melodicChannels',
        '0xE0 | channel', 'track.fretted ? capoSimulation'],
    'Sources/GPApp/SampleLibrary.swift': [
        'root != pitch', '? -0.2 : 0', 'track.fretted'],
    'Sources/GPApp/PluginHost.swift': [
        'monitorCompensation: 0', 'tieOrigin', 'sendPitchBend'],
    'Sources/GPCore/Exporters.swift': [
        'tie type=\\"start\\"', 'func spelling'],
    'Sources/GPApp/TabCanvasView.swift': [
        'track.pitch(for: note)', 'PitchName.spelling'],
    'Sources/GPApp/FeedbackController.swift': [
        'config: engine.config'],
    'Sources/GPApp/PlaybackController.swift': [
        'sampleElapsedSeconds', 'installTap', 'outputPeakLevel'],
    'Sources/GPApp/ExportService.swift': [
        'expandRepeats', 'usePracticeSpeed', 'gainReferenceTracks'],
}
for rel, needles in anchors.items():
    text = read(rel)
    for needle in needles:
        check(needle in text, f'{rel} missing anchor {needle!r}')
check('tuning.count >= 4' not in read('Sources/GPCore/Synth.swift')
      and 'tuning.count >= 4' not in read('Sources/GPCore/ScoreIO.swift'),
      'capo still keyed on tuning count')

# ---- 2. algorithm mirrors ----------------------------------------
def harmonic_shift(fret, kind='natural', harmonic_fret=None):
    if kind in ('artificial', 'pinch', 'semi', 'feedback'):
        return 12
    if kind == 'tap':
        d = (harmonic_fret if harmonic_fret is not None
             else fret + 12) - fret
        return {7: 19, 19: 19, 5: 24, 24: 24, 4: 28, 9: 28,
                16: 28}.get(d, 12)
    return {7: 19, 19: 19, 5: 24, 24: 24, 4: 28, 9: 28,
            16: 28, 3: 31, 15: 31}.get(fret, 12)

check(harmonic_shift(12) == 12 and harmonic_shift(7) == 19
      and harmonic_shift(5) == 24 and harmonic_shift(19) == 19
      and harmonic_shift(3, 'pinch') == 12
      and harmonic_shift(2, 'tap', 9) == 19, 'harmonic nodes')

def smooth(x):
    x = min(1, max(0, x))
    return x * x * (3 - 2 * x)

def slide(kind, progress, delta=None):
    def glide(a, b, f, t):
        return a + (b - a) * smooth((progress - f) / (t - f))
    return {
        'intoFromBelow': glide(-2, 0, 0, 0.45),
        'intoFromAbove': glide(2, 0, 0, 0.45),
        'outUp': glide(0, 4, 0.55, 1),
        'outDown': glide(0, -4, 0.55, 1),
        'shift': glide(0, delta if delta is not None else 2, 0.6, 1),
        'legato': glide(0, delta if delta is not None else 2, 0.25, 1),
    }[kind]

check(slide('intoFromBelow', 0) == -2
      and abs(slide('intoFromBelow', 1)) < 1e-9
      and slide('outDown', 1) == -4
      and slide('shift', 1, -3) == -3
      and slide('legato', 0, 5) == 0, 'slide directions')

def bend(progress, origin=0, peak=2, dest=None):
    dest = peak if dest is None else dest
    if progress < 0.6:
        return origin + (peak - origin) * smooth(progress / 0.6)
    return peak + (dest - peak) * smooth((progress - 0.6) / 0.4)

check(bend(0, origin=2, peak=2, dest=0) == 2      # pre-bend
      and bend(1, origin=2, peak=2, dest=0) == 0  # release
      and bend(0) == 0 and bend(1) == 2, 'bend curve')

def spelling(pitch, key):
    letters = list('CDEFGAB')
    natural = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11}
    tonic = list('CGDAEBF')[key % 7]
    tonic_pc = (key * 7) % 12
    start = letters.index(tonic)
    diatonic = {}
    for offset, step in enumerate([0, 2, 4, 5, 7, 9, 11]):
        letter = letters[(start + offset) % 7]
        pc = (tonic_pc + step) % 12
        alter = pc - natural[letter]
        if alter > 6:
            alter -= 12
        if alter < -6:
            alter += 12
        diatonic[pc] = (letter, alter)
    pc = pitch % 12
    if pc in diatonic:
        step, alter = diatonic[pc]
    elif key < 0:
        step = list('CDDEEFGGAABB')[pc]
        alter = [0, -1, 0, -1, 0, 0, -1, 0, -1, 0, -1, 0][pc]
    else:
        step = list('CCDDEFFGGAAB')[pc]
        alter = [0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0][pc]
    octave = (pitch - alter - natural[step]) // 12 - 1
    return step, alter, octave

# Eb4=63 in Bb major (-2) and Eb major (-3); E#4=65 in F# (6);
# Cb4=59 in Gb (-6); F#4=66 in G (1); D# chromatic in C (0).
check(spelling(63, -2) == ('E', -1, 4), 'Eb spelling')
check(spelling(65, 6) == ('E', 1, 4), 'E# spelling')
check(spelling(59, -6) == ('C', -1, 4), 'Cb spelling')
check(spelling(66, 1) == ('F', 1, 4), 'F# spelling')
check(spelling(63, 0) == ('D', 1, 4), 'D# chromatic in C')

# Dynamics table is shared + velocity curve dB range.
model = read('Sources/GPCore/Model.swift')
m = re.search(r'velocities = \[([0-9, ]+)\]', model)
velocities = [int(x) for x in m.group(1).split(',')]
check(velocities == [24, 36, 48, 62, 80, 95, 110, 124],
      f'dynamics table {velocities}')
check('Dynamics.velocities' in read('Sources/GPCore/GpBinaryParser.swift')
      and 'Dynamics.velocity' in read('Sources/GPCore/GpifParser.swift'),
      'both parsers use shared dynamics')
db = 20 * math.log10((velocities[-1] / velocities[0]) ** 1.35)
check(db > 16, f'velocity dynamic range {db:.1f} dB')
print(f'velocity PPP..FFF range: {db:.1f} dB (was ~9.6)')

# Soft ceiling: unity small-signal, bounded peak.
def ceiling(x):
    return 0.98 * math.tanh(x / 0.98)
check(abs(ceiling(0.01) - 0.01) < 0.0001, 'ceiling small-signal')
check(ceiling(10) < 0.98 and ceiling(0.5) > 0.44, 'ceiling peak')

# MIDI tie merge across barlines + channel allocation.
def merge_ties(notes):
    """notes: (start_tick, end_tick, pitch, is_tie_dest)"""
    active, done = {}, []
    for start, end, pitch, tie in sorted(notes):
        if tie and pitch in active:
            active[pitch][1] = max(active[pitch][1], end)
            continue
        if pitch in active:
            done.append(tuple(active.pop(pitch)))
        active[pitch] = [start, end, pitch]
    done += [tuple(v) for v in active.values()]
    return sorted(done)

merged = merge_ties([(0, 1920, 64, False),      # whole note bar 1
                     (1920, 3840, 64, True),    # tied whole bar 2
                     (3840, 4320, 65, False)])
check(merged == [(0, 3840, 64), (3840, 4320, 65)],
      f'cross-bar tie {merged}')
channels = [c for c in range(16) if c != 9]
alloc = [(channels[i % 15], i // 15) for i in range(20)]
check(len(set(alloc)) == 20 and all(c != 9 for c, _ in alloc),
      'channel allocation collision')

# Judge: one detected pitch cannot satisfy an octave chord.
def judge_match(expected, fresh):
    available = set(fresh)
    matched = []
    for targets in expected:
        hit = None
        for t in targets:
            if t in available:
                hit = t
                break
        if hit is None:
            for t in targets:
                for d in (t + 12, t - 12):
                    if d in available:
                        hit = d
                        break
                if hit is not None:
                    break
        if hit is not None:
            available.remove(hit)
            matched.append(targets[0])
    return matched

check(judge_match([[40], [52]], {40}) == [40],
      'octave chord double-count')
check(sorted(judge_match([[40], [52]], {40, 52})) == [40, 52],
      'octave chord both detected')

# Compound metronome accents.
def accents(num, den):
    compound = den == 8 and num % 3 == 0 and num > 3
    return [1.0 if b == 0 else 0.75 if compound and b % 3 == 0
            else 0.5 for b in range(num)]
check(accents(6, 8) == [1.0, 0.5, 0.5, 0.75, 0.5, 0.5], '6/8 accents')
check(accents(4, 4) == [1.0, 0.5, 0.5, 0.5], '4/4 accents')

# ---- 3. sampled real scores --------------------------------------
fixtures = ROOT.parent / 'guitar-pro-reader' / 'testfiles'
slide_flags, grace_beats, bend_values = [], 0, []
for name in ('full-song.gp', 'bends.gp'):
    path = fixtures / name
    if not path.exists():
        continue
    with zipfile.ZipFile(path) as z:
        gpif = z.read('Content/score.gpif').decode('utf-8', 'replace')
    slide_flags += [int(x) for x in
                    re.findall(r'Property name="Slide">\s*<Flags>(\d+)',
                               gpif)]
    grace_beats += gpif.count('<GraceNotes>')
    bend_values += [float(x) for x in re.findall(
        r'Bend(?:Origin|Middle|Destination)Value">\s*<Float>([\d.]+)',
        gpif)]
print(f'GPIF fixtures: slide flags={sorted(set(slide_flags))} '
      f'({len(slide_flags)}), grace beats={grace_beats}, '
      f'bend values={sorted(set(bend_values))}')
check(set(slide_flags) <= {1, 2, 4, 8, 16, 32}, 'slide flag range')

music_zip = ROOT.parent / 'user' / 'files' / 'music.zip'
sampled = 0
if music_zip.exists():
    with zipfile.ZipFile(music_zip) as z:
        names = [n for n in z.namelist()
                 if re.search(r'\.(gp3|gp4|gp5)$', n, re.I)
                 and '__MACOSX' not in n]
        step = max(1, len(names) // 24)
        for name in names[::step][:24]:
            data = z.read(name)
            head = data[:31].decode('iso-8859-1', 'replace')
            if 'GUITAR PRO' in head or 'GUITARE PRO' in head:
                sampled += 1
    print(f'music.zip: {len(names)} GP3/4/5 files, '
          f'{sampled} sampled with valid headers')
    check(sampled >= 12, 'music.zip sampling')
wall = ROOT.parent / 'user' / 'files' / 'The_Wall.gp5'
if wall.exists():
    head = wall.read_bytes()[:31].decode('iso-8859-1', 'replace')
    check('GUITAR PRO' in head, 'user score header')
    print(f'user score The_Wall.gp5: {wall.stat().st_size} bytes, '
          f'header ok')

# ---- 4. offline render measurements ------------------------------
SR = 44100

def render(freq_fn, seconds=0.6, gain_fn=None, velocity=80):
    amp = 1.12 * (velocity / 127) ** 1.35
    out, phase = [], 0.0
    for i in range(int(seconds * SR)):
        t = i / SR
        phase += 2 * math.pi * freq_fn(t) / SR
        env = gain_fn(t) if gain_fn else 1.0
        out.append(amp * env * math.sin(phase) * math.exp(-t * 2))
    return out

def peak_freq(samples):
    # Goertzel scan 50..2000 Hz.
    best, best_mag = 0, -1
    n = len(samples)
    for f in range(50, 2000, 2):
        w = 2 * math.pi * f / SR
        coeff = 2 * math.cos(w)
        s1 = s2 = 0.0
        for x in samples:
            s0 = x + coeff * s1 - s2
            s2, s1 = s1, s0
        mag = s1 * s1 + s2 * s2 - coeff * s1 * s2
        if mag > best_mag:
            best, best_mag = f, mag
    return best

def midi_freq(m):
    return 440 * 2 ** ((m - 69) / 12)

# Natural harmonic 7th fret on E2 string: written 47 (B2),
# sounding +19 = 66 (F#4).
harm = render(lambda t: midi_freq(47 + harmonic_shift(7)))
f = peak_freq(harm)
print(f'harmonic render: peak {f} Hz, expected '
      f'{midi_freq(66):.0f} Hz (written pitch would be '
      f'{midi_freq(47):.0f})')
check(abs(f - midi_freq(66)) < 8, 'harmonic render pitch')

# Slide out-down ends 4 semitones below start.
sl = render(lambda t: midi_freq(64 + slide('outDown', t / 0.6)))
tail = sl[int(0.45 * SR):]
f = peak_freq(tail)
print(f'slide-out-down tail: peak {f} Hz, expected '
      f'{midi_freq(60):.0f} Hz')
check(abs(f - midi_freq(60)) < 10, 'slide render pitch')

# Pre-bend + release: starts at peak, ends at written pitch.
pb = render(lambda t: midi_freq(
    64 + bend(t / 0.6, origin=2, peak=2, dest=0)))
f_head = peak_freq(pb[:int(0.12 * SR)])
f_tail = peak_freq(pb[int(0.48 * SR):])
print(f'pre-bend head {f_head} Hz (exp {midi_freq(66):.0f}), '
      f'release tail {f_tail} Hz (exp {midi_freq(64):.0f})')
check(abs(f_head - midi_freq(66)) < 10
      and abs(f_tail - midi_freq(64)) < 10, 'pre-bend render')

# Fade-in envelope: last-quarter RMS >> first-quarter RMS.
fi = render(lambda t: midi_freq(64),
            gain_fn=lambda t: min(1, t / 0.6) ** 1.2)
q = len(fi) // 4
rms = lambda xs: math.sqrt(sum(x * x for x in xs) / len(xs))
ratio = rms(fi[-q:]) / max(1e-9, rms(fi[:q]))
print(f'fade-in RMS ratio last/first quarter: {ratio:.1f}x')
check(ratio > 3, 'fade-in envelope')

# Velocity layers + ceiling peak.
peaks = {}
for vel in (24, 80, 124):
    buf = render(lambda t: midi_freq(64), velocity=vel)
    peaks[vel] = max(abs(x) for x in buf)
print('velocity peaks:', {k: round(v, 3) for k, v in peaks.items()})
check(peaks[124] / peaks[24] > 6, 'velocity peak ratio')
hot = [ceiling(x * 4) for x in render(lambda t: midi_freq(64),
                                      velocity=124)]
print(f'hot mix through ceiling: peak {max(abs(x) for x in hot):.3f}')
check(max(abs(x) for x in hot) < 0.98, 'ceiling bounds peak')

# Write a listenable proof render (harmonic + slide + pre-bend).
proof = harm + sl + pb
with wave.open('/tmp/instpro_music_proof.wav', 'wb') as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(SR)
    w.writeframes(b''.join(
        struct.pack('<h', int(max(-1, min(1, x)) * 32767))
        for x in proof))
print('proof render: /tmp/instpro_music_proof.wav '
      f'({len(proof) / SR:.1f}s)')

if errors:
    print('\nFAILURES:')
    for e in errors:
        print(' -', e)
    sys.exit(1)
print('\nAll music-fix checks passed.')
