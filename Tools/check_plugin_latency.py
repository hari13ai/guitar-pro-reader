#!/usr/bin/env python3
"""Unit verification for plugin latency display + PDC alignment.

No Swift toolchain is assumed (repo convention, cf. check_top5.py):
the pure alignment math in PluginHost.pdcCompensations is mirrored
here and exercised with simulated channel latencies, asserting that
latency + compensation is identical for every channel (= the max).
Static anchors pin the Swift formula, the delay-line wiring in both
engines, the macOS plugin-UI routes, and the entitlements, so drift
between this mirror and the app fails the check.
"""
import plistlib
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
live = read("Sources/GPApp/LiveAudio.swift")
panels = read("Sources/GPApp/Panels.swift")
store = read("Sources/GPApp/DocumentStore.swift")
loc = read("Sources/GPApp/Localization.swift")

# --- 1. Alignment math (mirror of PluginHost.pdcCompensations) ---
def pdc_compensations(channel_latencies, enabled):
    if not enabled or not channel_latencies:
        return [0.0] * len(channel_latencies)
    target = max(channel_latencies)
    return [max(0.0, target - lat) for lat in channel_latencies]


# Simulated channels: [render/master, monitor, per-track\n# plugin channels (instrument + serial effects summed)]
# in seconds, as AUAudioUnit.latency reports them.
scenarios = [
    [0.0, 0.0, 0.0],                       # no plugins
    [0.0107],                              # single channel
    [0.005, 0.0, 0.0213, 0.001],           # instrument is max
    [0.032, 0.004, 0.002, 0.002],          # master chain is max
    [0.001, 0.045, 0.003],                 # monitor chain is max
    [0.0, 0.0, 0.128, 0.064, 0.064, 0.0],  # lookahead limiter track
    [1.5, 0.25, 0.75],                     # extreme but < 2 s delay cap
]
for latencies in scenarios:
    comps = pdc_compensations(latencies, enabled=True)
    aligned = [lat + comp for lat, comp in zip(latencies, comps)]
    check(all(abs(a - max(latencies)) < 1e-12 for a in aligned),
          f"PDC misaligned: lat={latencies} comp={comps}")
    check(all(c >= 0 for c in comps),
          f"negative compensation: {comps}")
    check(comps[latencies.index(max(latencies))] == 0,
          f"max channel must get zero compensation: {comps}")
    off = pdc_compensations(latencies, enabled=False)
    check(off == [0.0] * len(latencies),
          f"PDC off must compensate nothing: {off}")

# Samples/ms conversion (PluginLatencyInfo): seconds * rate, rounded.
def samples(seconds, rate):
    return round(seconds * rate)

check(samples(512 / 48000, 48000) == 512, "samples conversion 48k")
check(samples(0.0107, 44100) == 472, "samples conversion 44.1k")
check(abs(0.0107 * 1000 - 10.7) < 1e-9, "ms conversion")

# --- 2. Swift anchors: formula + API + live refresh ---
for token in ["static func pdcCompensations(channelLatencies: [Double],",
              "return channelLatencies.map { max(0, target - $0) }",
              "unit.auAudioUnit.latency",
              "func channelLatency(trackIndex: Int?)",
              "func channelCompensation(trackIndex: Int?)",
              "var monitorLatency", "var monitorCompensation",
              "@Published var pdcEnabled",
              '"pluginPDCEnabled") as? Bool ?? true',
              "checkLatencyChanges()",
              "guard !slot.bypassed"]:
    check(token in host, f"PluginHost missing: {token}")

# --- 3. Delay lines actually inserted in both engines ---
for token in ["AVAudioUnitDelay()", "renderDelayNode",
              "channelDelayNodes", "node.feedback = 0",
              "node.wetDryMix = 100"]:
    check(token in playback, f"PlaybackController missing: {token}")
for token in ["monitorPDCNode", "AVAudioUnitDelay()",
              "compensationSeconds"]:
    check(token in live, f"LiveAudio missing: {token}")
check("wiring: wiring" in store
      and "updatedStemTracks: stemTrackIndexes()" in store,
      "DocumentStore does not forward plugin wiring/PDC")

# --- 4. Right-inspector plugin chain + mixer status + hover ---
# (Editing lives in the inspector, following the selected track;
# mixer strips show read-only per-track plugin status.)
for token in ["pdcLine", "pluginLatency(for: slot)",
              "channelLatency(",
              "channelCompensation(",
              "$plugins.pdcEnabled", "tipPluginLatency", "tipPluginPDC"]:
    check(token in panels, f"Panels missing: {token}")
for token in ["trackPluginStatus(index: index)",
              "masterPluginStatus", "pluginStatusView",
              "trackEffectChainView", "addTrackEffect"]:
    check(token in panels, f"Panels missing per-track UI: {token}")
for key in ["pluginLatency", "pluginCompensation",
            "tipPluginLatency", "tipPluginPDC"]:
    check(loc.count(f".{key}:") == 1, f"Localization entry missing: {key}")

# --- 5. macOS plugin UI routes (no early-return stub) ---
for token in ["requestViewController",
              "window.contentViewController = controller",
              "kAudioUnitProperty_CocoaUI", "AUCocoaUIBase",
              "pluginUINoViewBody", "PrivacySecurity",
              "reloadInProcess"]:
    check(token in host, f"PluginHost UI route missing: {token}")
check("requestViewController is iOS-only" not in host,
      "stale iOS-only stub comment still present")

# --- 6. Entitlements: hosting exceptions, no Gatekeeper lowering ---
with open(ROOT / "GuitarProReader.entitlements", "rb") as fh:
    ent = plistlib.load(fh)
for key in ["com.apple.security.cs.disable-library-validation",
            "com.apple.security.cs.allow-jit"]:
    check(ent.get(key) is True, f"entitlement missing/!true: {key}")
# Restricted entitlements need a provisioning profile; under ad-hoc
# signing they make macOS report the app as damaged. Non-sandboxed
# direct build (DAW-style) must carry none of them.
for key in ent:
    check("app-sandbox" not in key and "temporary-exception" not in key,
          f"restricted entitlement present: {key}")

if errors:
    print("check_plugin_latency: FAIL")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print("check_plugin_latency: OK "
      f"({len(scenarios)} alignment scenarios asserted)")
