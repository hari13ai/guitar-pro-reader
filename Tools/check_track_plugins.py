#!/usr/bin/env python3
"""Unit verification: per-track AU plugin channels.

Bug: AU effects could only be added to the playback master
chain; a track could carry at most one AU instrument, so e.g.
an amp sim on the guitar track alone was impossible.

No Swift toolchain is assumed (repo convention): the channel
routing / PDC model is mirrored here and exercised with three
tracks carrying different plugin states, asserting independence
(bypass/remove on one track never touches another), stem vs
instrument sourcing, premix exclusion, and per-channel PDC
alignment. Static anchors pin the Swift implementation.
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


host = read("Sources/GPApp/PluginHost.swift")
playback = read("Sources/GPApp/PlaybackController.swift")
store = read("Sources/GPApp/DocumentStore.swift")
panels = read("Sources/GPApp/Panels.swift")
synth = read("Sources/GPCore/Synth.swift")
loc = read("Sources/GPApp/Localization.swift")

# --- Mirror of PluginHost channel model ---
# slot: dict(name, kind instrument/effect, bypassed, loaded, latency)
class Track:
    def __init__(self, index):
        self.index = index
        self.instrument = None
        self.effects = []

    @property
    def active_instrument(self):
        s = self.instrument
        return s if s and s["loaded"] and not s["bypassed"] else None

    @property
    def loaded_effects(self):
        return [s for s in self.effects if s["loaded"]]

    @property
    def is_channel(self):
        return bool(self.active_instrument or self.loaded_effects)

    @property
    def needs_stem(self):
        return self.is_channel and not self.active_instrument

    @property
    def latency(self):
        total = 0.0
        if self.active_instrument:
            total += self.active_instrument["latency"]
        total += sum(s["latency"] for s in self.loaded_effects
                     if not s["bypassed"])
        return total


def slot(name, latency, bypassed=False, loaded=True):
    return dict(name=name, latency=latency,
                bypassed=bypassed, loaded=loaded)


def routing(tracks, master_latency, monitor_latency, pdc=True):
    """(premix, stems, instruments, compensations dict)."""
    channels = [t for t in tracks if t.is_channel]
    premix = [t.index for t in tracks if not t.is_channel]
    stems = [t.index for t in channels if t.needs_stem]
    instruments = [t.index for t in channels
                   if t.active_instrument]
    latencies = [master_latency, monitor_latency] + \
        [t.latency for t in channels]
    target = max(latencies) if latencies else 0
    comps = {}
    comps["master"] = max(0, target - master_latency) if pdc else 0
    comps["monitor"] = max(0, target - monitor_latency) if pdc else 0
    for t in channels:
        comps[t.index] = max(0, target - t.latency) if pdc else 0
    return premix, stems, instruments, comps, target


# Three tracks, three different plugin states + a plain track:
#  T0 guitar: AU instrument + 2 effects (one bypassed)
#  T1 bass:   sample stem + 1 effect (lookahead, highest latency)
#  T2 keys:   sample stem + 2 effects, instrument bypassed
#  T3 drums:  no plugins -> premix
t0, t1, t2, t3 = Track(0), Track(1), Track(2), Track(3)
t0.instrument = slot("AmpSimInst", 0.004)
t0.effects = [slot("Chorus", 0.001), slot("Reverb", 0.020, bypassed=True)]
t1.effects = [slot("LookaheadComp", 0.032)]
t2.instrument = slot("SynthInst", 0.008, bypassed=True)
t2.effects = [slot("Delay", 0.002), slot("EQ", 0.0005)]
tracks = [t0, t1, t2, t3]

premix, stems, instruments, comps, target = routing(
    tracks, master_latency=0.006, monitor_latency=0.0)
check(premix == [3], f"only plugin-free track in premix: {premix}")
check(stems == [1, 2], f"stem tracks (no active instrument): {stems}")
check(instruments == [0], f"instrument tracks: {instruments}")
# Latencies: T0 .004+.001 (bypassed reverb excluded), T1 .032,
# T2 .0025 (bypassed instrument excluded), master .006.
check(abs(t0.latency - 0.005) < 1e-12, f"T0 latency {t0.latency}")
check(abs(t2.latency - 0.0025) < 1e-12, f"T2 latency {t2.latency}")
check(abs(target - 0.032) < 1e-12, f"PDC target {target}")
for name, lat in [("master", 0.006), ("monitor", 0.0),
                  (0, t0.latency), (1, t1.latency), (2, t2.latency)]:
    check(abs(lat + comps[name] - target) < 1e-12,
          f"PDC misaligned {name}: lat={lat} comp={comps[name]}")
check(comps[1] == 0, "highest-latency track gets zero compensation")

# Independence: bypass T1's only effect -> still a channel (dry
# stem), latency drops, T0/T2 states untouched, target falls.
t1.effects[0]["bypassed"] = True
premix, stems, instruments, comps, target = routing(
    tracks, master_latency=0.006, monitor_latency=0.0)
check(stems == [1, 2] and premix == [3],
      "bypassed effect keeps dry-stem channel")
check(abs(target - 0.006) < 1e-12,
      f"target must fall to master after bypass: {target}")
check(t0.effects[1]["bypassed"] and not t0.effects[0]["bypassed"]
      and t2.instrument["bypassed"],
      "bypassing T1 must not touch T0/T2")
t1.effects[0]["bypassed"] = False

# Remove T2's effects + instrument bypassed -> back to premix
# (sample render), not silence. Unbypass instrument -> source
# switches stem->instrument, effects (none) unaffected.
t2.effects = []
premix, stems, instruments, comps, target = routing(
    tracks, master_latency=0.006, monitor_latency=0.0)
check(premix == [2, 3] and stems == [1],
      f"bypassed instrument alone returns to premix: {premix}")
t2.instrument["bypassed"] = False
premix, stems, instruments, comps, target = routing(
    tracks, master_latency=0.006, monitor_latency=0.0)
check(instruments == [0, 2] and stems == [1],
      "unbypassed instrument replaces stem source")

# Loading/failed instrument with effects -> stem fallback.
t0.instrument["loaded"] = False
premix, stems, instruments, comps, target = routing(
    tracks, master_latency=0.006, monitor_latency=0.0)
check(0 in stems and 0 not in premix,
      "loading instrument must stem through effects, not silence")
t0.instrument["loaded"] = True

# PDC off: no compensation anywhere.
_, _, _, comps, _ = routing(tracks, 0.006, 0.0, pdc=False)
check(all(v == 0 for v in comps.values()), "PDC off compensates 0")

# --- Static anchors: Swift implementation ---
for token in ["case trackEffect", "trackEffectSlots",
              "func addTrackEffect(", "func effectSlots(trackIndex:",
              "var channelTrackIndexes", "var stemTrackIndexes",
              "struct TrackPluginChannel",
              "struct PlaybackPluginWiring",
              "auTrackEffectSlots", "slotKey",
              "legacyStateFileURL"]:
    check(token in host, f"PluginHost missing: {token}")
# Instrument bypass must hand track back to sample (not silence).
check("trackSlots.filter { $0.isLoaded && !$0.bypassed }" in host,
      "instrumentTrackIndexes must exclude bypassed instruments")
for token in ["stemPlayers", "channelDelayNodes",
              "channelMixerNodes", "renderStemWindow",
              "func setPluginUnits(wiring:",
              "hasSameUnits(as: pluginWiring)",
              "updatedExcludedTracks", "updatedStemTracks",
              "playAllPlayers()"]:
    check(token in playback, f"PlaybackController missing: {token}")
# Serial chain: source -> each effect -> mixer -> delay.
check("for unit in channel.effects {" in playback
      and "engine.connect(mixer, to: delay" in playback,
      "track effects must connect serially before PDC delay")
# Position snapshot preserved through the new wiring path.
for token in ["let snapshotQuarter = interpolatedQuarter(at: Date())",
              "pendingResumeElapsed = snapshotElapsed",
              "stopInternal(resetPosition: false, keepTransportState: true,"]:
    check(token in playback, f"position snapshot broken: {token}")
for token in ["excludedTracks", "stemTrackIndexes",
              "func renderStemWindow("]:
    check(token in synth, f"Synth missing: {token}")
check("options.excludedTracks.contains(focus)" in synth,
      "focus track must not double-sound in premix")
for token in ["excludedTrackIndexes()", "stemTrackIndexes()",
              "userAudibleTrackIndexes()",
              "options.stemTrackIndexes = stemTrackIndexes()",
              "plugins.chainFingerprint"]:
    check(token in store, f"DocumentStore missing: {token}")
for token in ["trackEffectChainView", "addTrackEffect",
              "trackPluginStatus(index: index)",
              "masterPluginStatus", "pluginStatusView"]:
    check(token in panels, f"Panels missing: {token}")
# Inspector follows selection for both instrument and effects.
check("plugins.effectSlots(trackIndex: trackIndex)" in panels
      and "let trackIndex = store.selectedTrackIndex" in panels,
      "inspector effect chain must follow selected track")
check(loc.count(".pluginTrackEffects:") == 1,
      "Localization missing pluginTrackEffects")

if errors:
    print("check_track_plugins: FAIL")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print("check_track_plugins: OK (3-track independent chains, "
      "stem/instrument/premix routing, PDC alignment, "
      "bypass/remove/loading fallbacks + static anchors)")
