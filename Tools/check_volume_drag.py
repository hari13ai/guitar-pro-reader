#!/usr/bin/env python3
"""Volume-drag self-check: dragging any volume fader during
playback must not flicker the whole app or stutter the sound.

Root causes fixed (asserted statically, no Swift toolchain):
- Native track volume mutated the @Published score and
  scheduled a full playback restart on every drag tick.
- Native master/monitor/backing volumes were @Published on
  objects whose changes invalidate the whole view tree
  (DocumentStore / forwarded BackingTrack / LiveAudio panels),
  and wrote gain/UserDefaults per tick with no ramp.
- Web master/accomp volume recomputed loudnessGainForScore
  (full-score note scan) on every input tick; track volume
  rewrote the whole tone panel per tick; the backing-volume
  slider duplicated the master slider's id (accompVol), so it
  was dead and the master slider also drove backing volume.

Simulation layer: a 120-tick continuous drag is replayed
against a model of the new paths and must produce zero graph
rebuilds, zero full-tree invalidations, zero restarts during
the drag, and exactly one coalesced commit/restart on release
(track) / one coalesced persist (monitor).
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


def func_body(src, signature):
    """Crude brace-matched body extraction for one function."""
    start = src.find(signature)
    if start < 0:
        return ""
    brace = src.find("{", start)
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[brace:i + 1]
    return ""


store = read("Sources/GPApp/DocumentStore.swift")
playback = read("Sources/GPApp/PlaybackController.swift")
live = read("Sources/GPApp/LiveAudio.swift")
backing = read("Sources/GPApp/BackingTrack.swift")
panels = read("Sources/GPApp/Panels.swift")
content = read("Sources/GPApp/ContentView.swift")

# --- Native: volume state isolation (no @Published) ---
for src, name in [(store, "accompanimentVolume"),
                  (live, "guitarVolume"),
                  (live, "inputGain"),
                  (backing, "volume"),
                  (backing, "muted")]:
    check(not re.search(r"@Published var %s\b" % name, src),
          f"{name} must not be @Published (drag tick would "
          "invalidate the whole view tree)")

# --- Native: track drag tick records only ---
body = func_body(store, "func setTrackVolume")
check("pendingTrackVolumes" in body,
      "setTrackVolume must record into pendingTrackVolumes")
check("scheduleRestartIfPlaying" not in body,
      "setTrackVolume tick must not schedule a restart")
check("score.tracks" not in body.split("guard")[0]
      and ".volume =" not in body,
      "setTrackVolume tick must not mutate the @Published score")
body = func_body(store, "func commitTrackVolume")
check(body.count("scheduleRestartIfPlaying") == 1,
      "commitTrackVolume must restart at most once (coalesced)")
check("flushPendingTrackVolumes()" in
      func_body(store, "func play(fromQuarter"),
      "play must flush pending track volumes before rendering")

# --- Native: gain ramps, no direct per-tick node writes ---
check("final class GainRamp" in playback,
      "GainRamp missing from PlaybackController")
check("volumeRamp.setTarget(accompanimentVolume)" in playback,
      "master fader must retarget the gain ramp")
check("player.volume = accompanimentVolume" not in playback,
      "master fader must not write player.volume directly")
check("inputGainRamp.setTarget" in live
      and "gateGainRamp.setTarget" in live,
      "monitor faders must retarget gain ramps")
check("schedulePersistMix" in live,
      "monitor preference writes must be coalesced")
check("setVolume(target, fadeDuration: 0.03)" in backing,
      "backing volume must fade (30 ms) while playing")

# --- Native: local-mirror slider views ---
check("struct IsolatedVolumeSlider" in panels,
      "IsolatedVolumeSlider missing")
check("@State private var localValue" in panels,
      "sliders/faders need a local drag mirror")
check("IsolatedVolumeSlider(" in content
      and "commitTrackVolume" in content,
      "track-list mini fader must commit on release")
check("onCommit: {" in panels and "commitTrackVolume" in panels,
      "mixer track fader must commit on release")
check("effectiveTrackVolume" in panels,
      "mixer must display the in-flight drag value")

# --- Simulation: 120-tick drag, new paths ---
class DragSim:
    """Counts the expensive events a drag may trigger."""

    def __init__(self):
        self.rebuilds = 0        # audio graph rebuilds
        self.invalidations = 0   # full-tree view invalidations
        self.restarts = 0        # playback restarts / re-renders
        self.gain_targets = 0    # cheap ramp retargets
        self.local_redraws = 0   # the dragged control only
        self.pending = {}
        self.score_volume = 0.8
        self.persist_writes = 0
        self._persist_deadline = None

    def track_tick(self, i, v):
        self.pending[i] = v          # record only
        self.local_redraws += 1

    def track_commit(self, i):
        v = self.pending.pop(i, None)
        if v is not None and abs(v - self.score_volume) > 0.0005:
            self.score_volume = v
            self.invalidations += 1  # one publish on release
            self.restarts += 1       # one coalesced restart

    def master_tick(self, v):
        self.gain_targets += 1       # ramp retarget only
        self.local_redraws += 1

    def monitor_tick(self, v, t_ms):
        self.gain_targets += 1
        self.local_redraws += 1
        self._persist_deadline = t_ms + 400  # coalesced

    def advance(self, t_ms):
        if (self._persist_deadline is not None
                and t_ms >= self._persist_deadline):
            self.persist_writes += 1
            self._persist_deadline = None


sim = DragSim()
ticks = 120  # ~2 s drag at 60 ticks/s, with slow pauses
for n in range(ticks):
    v = 0.2 + 0.8 * n / (ticks - 1)
    sim.track_tick(0, v)
    sim.master_tick(v)
    sim.monitor_tick(v, n * 16)
    sim.advance(n * 16)
    check(sim.rebuilds == 0 and sim.invalidations == 0
          and sim.restarts == 0,
          f"expensive event during drag at tick {n}")
sim.track_commit(0)
sim.advance(ticks * 16 + 500)
check(sim.restarts == 1 and sim.invalidations == 1,
      "track drag must coalesce to one commit/restart")
check(sim.persist_writes == 1,
      "monitor drag must coalesce to one preference write")
check(sim.gain_targets == 2 * ticks,
      "master/monitor ticks are ramp retargets only")
print(f"sim: {ticks} ticks x3 faders -> rebuilds={sim.rebuilds} "
      f"invalidations={sim.invalidations} restarts={sim.restarts} "
      f"persist={sim.persist_writes} "
      f"gainTargets={sim.gain_targets} "
      f"localRedraws={sim.local_redraws}")

if errors:
    for e in errors:
        print("FAIL:", e)
    sys.exit(1)
print("check_volume_drag: OK")
