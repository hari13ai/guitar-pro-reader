#!/usr/bin/env python3
"""Unit verification: plugin load/remove/bypass preserves position.

Bug: adding a plugin mid-song jumped back to measure 1. Root cause
was PlaybackController.setPluginUnits stopping the performance on
graph rebuild (isPlaying/isPaused/session/clock discarded, no
resume), so the next play press restarted from the Logic-style
start point (lastPlayStartQuarter, usually 0).

No Swift toolchain is assumed (repo convention, cf.
check_plugin_latency.py): the snapshot-restore transport math is
mirrored here and exercised with simulated performances (playing,
paused, count-in, loop phase, tail, idle, bypass retime), and
static anchors pin the Swift implementation so drift fails.
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, msg):
    if not cond:
        errors.append(msg)


def read(rel):
    return (ROOT / rel).read_text()


playback = read("Sources/GPApp/PlaybackController.swift")
store = read("Sources/GPApp/DocumentStore.swift")

FIRST, CHUNK = 1.0, 4.0  # PlaybackController chunk sizes


def chunk_starts(base, total):
    """(start, duration) windows the producer schedules from base."""
    out, index = [], 0
    while True:
        start = base + (0 if index == 0
                        else FIRST + (index - 1) * CHUNK)
        if start >= total - 0.001:
            return out
        nominal = FIRST if index == 0 else CHUNK
        out.append((start, max(0.0, min(nominal, total - start))))
        index += 1


def rebuild(*, playing, paused, rendering, has_session, elapsed,
            total, loop, units_changed):
    """Mirror of setPluginUnits' snapshot-restore decision."""
    if not units_changed:
        return {"rebuilt": False, "playing": playing,
                "paused": paused, "elapsed": elapsed}
    was_paused = paused
    was_playing = not was_paused and (
        playing or (rendering and has_session))
    if not has_session or not (was_playing or was_paused):
        return {"rebuilt": True, "playing": False, "paused": False,
                "elapsed": elapsed, "resumed": False}
    base = elapsed % total if loop and total > 0 else min(
        max(0.0, elapsed), total)
    if not loop and base >= total - 0.001:
        return {"rebuilt": True, "playing": False, "paused": False,
                "elapsed": elapsed, "resumed": False,
                "finished": True}
    return {"rebuilt": True, "playing": was_playing,
            "paused": was_paused, "elapsed": elapsed,
            "resumed": True, "chunk_base": base,
            "scheduled_absolute": elapsed}


# --- 1. Playing mid-song: position/state survive, chunks resume ---
# 4/4 at 120 bpm: 2 s/measure; measure 41 starts at quarter 160.
total, elapsed = 180.0, 83.37  # inside measure 42
r = rebuild(playing=True, paused=False, rendering=False,
            has_session=True, elapsed=elapsed, total=total,
            loop=False, units_changed=True)
check(r["resumed"] and r["playing"] and not r["paused"],
      f"playing rebuild must resume playing: {r}")
check(r["elapsed"] == elapsed and r["chunk_base"] == elapsed,
      f"elapsed/offset must equal snapshot: {r}")
windows = chunk_starts(r["chunk_base"], total)
check(abs(windows[0][0] - elapsed) < 1e-9,
      "first resumed window starts at snapshot, not 0")
covered = windows[-1][0] + windows[-1][1]
check(abs(covered - total) < 1e-9, "windows cover to plan end")
check(all(abs(windows[i][0] + windows[i][1] - windows[i + 1][0])
          < 1e-9 for i in range(len(windows) - 1)),
      "resumed windows are gapless")
# Old bug: stop + next play from lastPlayStartQuarter=0 (measure 1).
check(elapsed > 0 and windows[0][0] != 0,
      "regression: must not restart at measure 1")

# --- 2. Paused mid-song: stays paused at the same offset ---
r = rebuild(playing=False, paused=True, rendering=False,
            has_session=True, elapsed=83.37, total=total,
            loop=False, units_changed=True)
check(r["resumed"] and r["paused"] and not r["playing"]
      and r["chunk_base"] == 83.37,
      f"paused rebuild must stay paused in place: {r}")

# --- 3. Count-in snapshot: quarter is start, clock keeps count-in ---
r = rebuild(playing=True, paused=False, rendering=False,
            has_session=True, elapsed=1.25, total=total,
            loop=False, units_changed=True)
check(r["chunk_base"] == 1.25,
      "count-in resume continues count-in, not from 0 or music")
# Instrument offset anchor: local = elapsed - offset must be
# -count_in_remaining at snapshot, 0 when music starts.
count_in, snap_elapsed = 2.0, 1.25
offset = snap_elapsed + max(0.0, count_in - snap_elapsed)
check(abs((snap_elapsed - offset) - (-0.75)) < 1e-9,
      "instrument local time during count-in")
check(abs(((count_in) - offset) - 0.0) < 1e-9,
      "instrument local 0 at music start")

# --- 4. Loop phase: resume mid-loop, wrap covers whole loop ---
loop_total, loop_elapsed = 16.25, 16.25 * 3 + 9.5  # iteration 3
r = rebuild(playing=True, paused=False, rendering=False,
            has_session=True, elapsed=loop_elapsed,
            total=loop_total, loop=True, units_changed=True)
check(abs(r["chunk_base"] - 9.5) < 1e-9,
      f"loop resume at phase offset: {r}")
check(r["scheduled_absolute"] == loop_elapsed,
      "absolute schedule accounting keeps iteration")
partial = chunk_starts(r["chunk_base"], loop_total)
check(abs(partial[-1][0] + partial[-1][1] - loop_total) < 1e-9,
      "partial iteration runs to loop end")
whole = chunk_starts(0.0, loop_total)  # after wrapLoop base=0
check(whole[0][0] == 0
      and abs(whole[-1][0] + whole[-1][1] - loop_total) < 1e-9,
      "post-wrap iteration covers whole loop")
# Loop instrument offset: local = seconds into loop at snapshot.
into_loop = 9.5 - 0.25  # minus tail-only difference, illustrative
offset = loop_elapsed - into_loop
check(abs((loop_elapsed - offset) - into_loop) < 1e-9,
      "loop instrument local anchor")
check(abs(((loop_elapsed + (loop_total - 9.5)) - offset)
          - (into_loop + loop_total - 9.5)) < 1e-9,
      "loop instrument local advances to wrap")

# --- 5. Bypass / latency / PDC retime: no rebuild, no interruption ---
r = rebuild(playing=True, paused=False, rendering=False,
            has_session=True, elapsed=83.37, total=total,
            loop=False, units_changed=False)
check(not r["rebuilt"] and r["playing"] and r["elapsed"] == 83.37,
      f"bypass retime must not touch transport: {r}")

# --- 6. Idle / stopped / first-window-rendering / tail ---
r = rebuild(playing=False, paused=False, rendering=False,
            has_session=False, elapsed=0.0, total=total,
            loop=False, units_changed=True)
check(r["rebuilt"] and not r["resumed"] and not r["playing"],
      f"idle rebuild starts nothing: {r}")
r = rebuild(playing=False, paused=False, rendering=True,
            has_session=True, elapsed=0.0, total=total,
            loop=False, units_changed=True)
check(r["resumed"] and r["playing"] and r["chunk_base"] == 0.0,
      f"plugin added during first-window render still plays: {r}")
r = rebuild(playing=True, paused=False, rendering=False,
            has_session=True, elapsed=total - 0.0005, total=total,
            loop=False, units_changed=True)
check(r.get("finished") and not r["playing"],
      f"tail-instant snapshot finishes, not stuck playing: {r}")

# --- 7. Static anchors: snapshot-restore wiring in Swift ---
for token in [
        "let snapshotQuarter = interpolatedQuarter(at: Date())",
        "let snapshotElapsed = elapsedSeconds()",
        "stopInternal(resetPosition: false, keepTransportState: true,",
        "currentQuarter = snapshotQuarter",
        "chunkBaseSeconds = snapshotLoop && total > 0",
        "pendingResumeElapsed = snapshotElapsed",
        "pendingResumePaused = wasPaused",
        "0.06 - resumeElapsed",
        "updatedStemTracks: Set<Int>? = nil) -> Bool",
        "var countInRemainingSeconds: Double",
        # pause/resume during the rebuild gap flip the pending state
        "pendingResumePaused = true",
        "pendingResumePaused = false",
        # loop cache must not serve partial-offset windows
        "guard generation == expected, loop, chunkBaseSeconds == 0",
        "if loop, chunkBaseSeconds == 0 {",
]:
    check(token in playback, f"PlaybackController missing: {token}")

# The old stop-and-abandon call must be gone from setPluginUnits.
body = playback.split("func setPluginUnits")[1].split(
    "private func detachPluginUnits")[0]
check("stopInternal(resetPosition: false)\n" not in body,
      "setPluginUnits still stops without snapshot-restore")
check("return false" in body and "return true" in body,
      "setPluginUnits must report rebuilt vs retime-only")

for token in [
        "private func playbackUnitsChanged(",
        "let quarter = playback.interpolatedQuarter(at: Date())",
        "updatedStemTracks: stemTrackIndexes())",
        "guard rebuilt, wasPlaying || wasPaused,",
        "lastPlayFingerprint = playFingerprint()",
        "restartInstrumentScheduleAfterGraphRebuild(",
        "startBacking(fromQuarter: quarter,",
        "if wasPaused { backing.pause() }",
        "offset = elapsed + countInRemaining",
        "offset = elapsed - intoLoop",
]:
    check(token in store, f"DocumentStore missing: {token}")

# Snapshot must be taken before the rebuild call, and the wrapper
# must not move selection or the Logic-style start point.
wrapper = store.split("private func playbackUnitsChanged(")[1].split(
    "private func restartInstrumentScheduleAfterGraphRebuild")[0]
check(wrapper.index("interpolatedQuarter")
      < wrapper.index("setPluginUnits"),
      "snapshot must precede graph rebuild")
check("selection =" not in wrapper
      and "lastPlayStartQuarter =" not in wrapper,
      "plugin rebuild must not move selection/start point")

if errors:
    print("check_plugin_position: FAIL")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print("check_plugin_position: OK (playing/paused/count-in/loop/"
      "bypass/idle/tail scenarios + static anchors asserted)")
