#!/usr/bin/env python3
"""Verification for macOS sound-card input/output routing.

Bug: a non-default input device could be selected yet deliver no
level, and a selected output device could stay silent.
AVAudioEngine silently keeps its input node on the internal
CADefaultDeviceAggregate when kAudioOutputUnitProperty_CurrentDevice
points at a non-default device, the playback graph rebuild created
a fresh engine on the default output, and device sets discarded
their OSStatus with no read-back.

Fix (Ardour CoreAudio backend logic): separate input/output
devices are wrapped in a private aggregate device both I/O nodes
point at; a single device binds directly; every bind is verified
by reading the current device back and failures are reported;
sample rates are aligned before aggregation; the playback engine
saves its output selection, re-applies it on graph rebuild and
engine start, stops before changing device, and re-applies on
AVAudioEngineConfigurationChange.

No Swift toolchain is assumed (repo convention): the sample-rate
alignment decision is mirrored here and exercised with simulated
devices; static anchors pin the aggregate description, the
bind/verify/fail paths, ordering (align -> create -> bind ->
verify -> channelMap -> connect; stop -> set -> prepare ->
restart), aggregate teardown, and the untouched iOS paths.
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


live = read("Sources/GPApp/LiveAudio.swift")
playback = read("Sources/GPApp/PlaybackController.swift")


# --- 1. Sample-rate alignment mirror (AudioDeviceManager
#        .alignSampleRates) ---
class Device:
    def __init__(self, rate, supported):
        self.rate = rate
        self.supported = supported  # set of rates, or None=unknown

    def supports(self, hertz):
        return self.supported is None or hertz in self.supported

    def set_rate(self, hertz):
        # setNominalSampleRate: only advertised rates take.
        if self.supports(hertz):
            self.rate = hertz
        return self.rate


def align(inp, out, preferred=None):
    if inp is None or out is None or inp is out:
        dev = inp or out
        if dev is None:
            return None
        return dev.set_rate(preferred) if preferred else dev.rate
    if preferred:
        inp.set_rate(preferred)
        out.set_rate(preferred)
        return inp.rate
    if inp.rate and out.rate and abs(inp.rate - out.rate) < 1:
        return inp.rate
    if inp.rate and out.supports(inp.rate):
        out.set_rate(inp.rate)
        if out.rate and abs(out.rate - inp.rate) < 1:
            return inp.rate
    if out.rate and inp.supports(out.rate):
        inp.set_rate(out.rate)
        if inp.rate and abs(inp.rate - out.rate) < 1:
            return inp.rate
    for hertz in (48000, 44100, 96000, 88200, 192000, 32000):
        if inp.supports(hertz) and out.supports(hertz):
            inp.set_rate(hertz)
            out.set_rate(hertz)
            break
    return inp.rate


ALL = {44100, 48000, 88200, 96000, 192000}
# Already aligned: untouched.
i, o = Device(48000, ALL), Device(48000, ALL)
check(align(i, o) == 48000 and o.rate == 48000, "aligned rates moved")
# Follow: input rate wins, output follows.
i, o = Device(44100, ALL), Device(48000, ALL)
check(align(i, o) == 44100 and o.rate == 44100,
      "output did not follow input rate")
# Output cannot run at input rate: input follows output.
i, o = Device(96000, ALL), Device(48000, {48000})
check(align(i, o) == 48000 and i.rate == 48000,
      "input did not follow output rate")
# Neither can follow the other: first common advertised rate.
i, o = Device(192000, {192000, 48000}), Device(44100, {44100, 48000})
align(i, o)
check(i.rate == o.rate == 48000, f"no common rate picked: {i.rate}/{o.rate}")
# No common rate at all: rates left as-is (aggregate creation /
# bind verification downstream reports, nothing silently forced).
i, o = Device(192000, {192000}), Device(44100, {44100})
align(i, o)
check((i.rate, o.rate) == (192000, 44100), "uncommon rates forced")
# Explicit preference requested from both.
i, o = Device(44100, ALL), Device(44100, ALL)
check(align(i, o, preferred=96000) == 96000 and o.rate == 96000,
      "explicit rate not applied to both")
# Single device / same device.
i = Device(44100, ALL)
check(align(i, i) == 44100 and align(i, None, 48000) == 48000,
      "single-device alignment wrong")
check(align(None, None) is None, "no-device alignment not nil")


# --- 2. AudioDeviceManager: status, read-back, aggregate ---
for token in [
        "static func setDevice(_ deviceID: UInt32?,\n"
        "                          on node: AVAudioIONode) -> OSStatus",
        "return AudioUnitSetProperty(",
        "static func currentDevice(on node: AVAudioIONode) -> UInt32?",
        "AudioUnitGetProperty(",
        "static func deviceUID(_ deviceID: UInt32?) -> String?",
        "kAudioDevicePropertyDeviceUID",
        "static func createPrivateAggregate(inputID: UInt32,",
        "outputID: UInt32)",
        "-> (deviceID: UInt32?, status: OSStatus)",
        "kAudioAggregateDeviceNameKey:",
        "kAudioAggregateDeviceUIDKey:",
        "kAudioAggregateDeviceIsPrivateKey: true",
        "kAudioAggregateDeviceIsStackedKey: false",
        "kAudioAggregateDeviceMainSubDeviceKey: outputUID",
        "kAudioAggregateDeviceSubDeviceListKey:",
        "kAudioSubDeviceUIDKey: outputUID",
        "kAudioSubDeviceUIDKey: inputUID",
        "kAudioSubDeviceDriftCompensationKey: false",
        "kAudioSubDeviceDriftCompensationKey: true",
        "AudioHardwareCreateAggregateDevice(",
        "description as CFDictionary, &aggregateID)",
        "static func destroyAggregate(_ deviceID: UInt32)",
        "AudioHardwareDestroyAggregateDevice(",
        "static func alignSampleRates(inputID: UInt32?,",
        "preferredHertz: Double?) -> Double?",
]:
    check(token in live, f"LiveAudio manager missing: {token}")

# Output sub-device listed first (aggregate output channels start
# with the output device), input second with drift compensation.
agg = live[live.index("createPrivateAggregate"):]
check(agg.index("kAudioSubDeviceUIDKey: outputUID")
      < agg.index("kAudioSubDeviceUIDKey: inputUID"),
      "aggregate sub-device order is not output-first")
check(agg.index("kAudioSubDeviceDriftCompensationKey: false")
      < agg.index("kAudioSubDeviceDriftCompensationKey: true"),
      "drift compensation not output-off/input-on")


# --- 3. Live monitor: aggregate bind, verify, fail, teardown ---
for token in [
        "private var aggregateDeviceID: UInt32?",
        "private var inputChannelOffset = 0",
        "AudioDeviceManager.alignSampleRates(",
        "createPrivateAggregate(inputID: inputID,",
        "aggregateDeviceID = aggregateID",
        "inputChannelOffset = outputDevice?.inputChannels ?? 0",
        "AudioDeviceManager.destroyAggregate(aggregateDeviceID)",
        "audio-aggregate-device-create-failed",
        "audio-aggregate-device-bind-failed",
        "audio-input-device-bind-failed",
        "audio-output-device-bind-failed",
        "boundInput == aggregateID",
        "boundOutput == aggregateID",
        "NSNumber(value: channelOffset + inputChannel - 1)",
        "? channelOffset + inputChannel : 0",
]:
    check(token in live, f"LiveAudio monitor missing: {token}")

# Ordering inside buildAndStart: align rates -> create aggregate
# -> bind both nodes -> verify -> channelMap -> connect input.
build = live[live.index("private func buildAndStart()"):]
order = ["alignSampleRates(", "createPrivateAggregate(",
         "setDevice(\n                aggregateID, on: input)",
         "setDevice(\n                aggregateID, on: engine.outputNode)",
         "boundInput == aggregateID",
         "input.auAudioUnit.channelMap",
         "engine.connect(input, to: channelMixer"]
positions = [build.find(t) for t in order]
check(all(p >= 0 for p in positions),
      f"buildAndStart ordering tokens missing: {positions}")
check(positions == sorted(positions),
      f"buildAndStart order wrong: {list(zip(order, positions))}")

# Teardown stops the engine before destroying the aggregate.
teardown = live[live.index("private func teardownEngine()"):]
teardown = teardown[:teardown.index("private func failStart")]
check(teardown.index("engine?.stop()")
      < teardown.index("destroyAggregate"),
      "aggregate destroyed before engine stop")
# failStart goes through teardown, so a failed bind cannot leak
# the aggregate.
check("private func failStart(_ message: String) {\n"
      "        teardownEngine()" in live,
      "failStart does not tear down (aggregate leak)")


# --- 4. Playback: saved selection, stop-set-prepare-restart,
#        rebuild/start re-apply, configuration change ---
for token in [
        "private var selectedOutputDeviceID: UInt32?",
        "selectedOutputDeviceID = deviceID",
        "private func applySelectedOutputDevice(",
        "bound == deviceID",
        "audio-output-device-bind-failed",
        ".AVAudioEngineConfigurationChange",
        "private func handleEngineConfigurationChange()",
        "changed === self.engine",
        "import CoreAudio",
]:
    check(token in playback, f"PlaybackController missing: {token}")

# setOutputDevice order: save -> stop -> set -> prepare -> restart.
setter = playback[playback.index("func setOutputDevice"):]
setter = setter[:setter.index("private func applySelectedOutputDevice")]
order = ["selectedOutputDeviceID = deviceID", "engine.stop()",
         "applySelectedOutputDevice(", "engine.prepare()",
         "startEngineIfNeeded()"]
positions = [setter.find(t) for t in order]
check(all(p >= 0 for p in positions)
      and positions == sorted(positions),
      f"setOutputDevice order wrong: {list(zip(order, positions))}")

# buildGraph (fresh engine) and startEngineIfNeeded both
# re-apply the saved device; start refuses on bind failure.
graph = playback[playback.index("private func buildGraph()"):]
graph = graph[:graph.index("func resetForNewScore")]
check("applySelectedOutputDevice(reportFailure: false)" in graph,
      "buildGraph does not re-apply output device")
starter = playback[playback.index("func startEngineIfNeeded"):]
starter = starter[:starter.index("private func reportEngineFailure")]
check("applySelectedOutputDevice(" in starter
      and starter.index("applySelectedOutputDevice(")
      < starter.index("try engine.start()"),
      "engine start does not verify output device first")

# No call site may discard a device set without verification:
# every setDevice call is inside AudioDeviceManager or paired
# with a currentDevice read-back in the same function.
for name, text in [("LiveAudio", live), ("Playback", playback)]:
    start = 0
    while True:
        at = text.find("AudioDeviceManager.setDevice(", start)
        if at < 0:
            break
        check("currentDevice(" in text[at:at + 1200],
              f"{name}: setDevice without read-back verification")
        start = at + 1


# --- 5. iOS paths untouched ---
for token in ["session.setCategory(.playAndRecord",
              "session.setPreferredInput(port)",
              "try session.setActive(true)"]:
    check(token in live, f"iOS live path missing: {token}")
check("session.category != .playAndRecord" in playback,
      "iOS playback session path missing")
# Aggregate/CoreAudio code stays macOS-gated.
check(live.count("#if os(macOS)") >= 4,
      "LiveAudio macOS gating reduced")
check("#if os(macOS)\nimport CoreAudio\n#endif" in playback,
      "Playback CoreAudio import not macOS-gated")

# --- 6. Microphone TCC: usage description + hardened-runtime
#        audio-input entitlement + requestAccess call site.
#        Missing entitlement = no prompt, app absent from
#        Privacy & Security > Microphone (user-hit bug). ---
check("NSMicrophoneUsageDescription" in read("Info.plist"),
      "Info.plist missing NSMicrophoneUsageDescription")
check("<key>com.apple.security.device.audio-input</key><true/>"
      in read("GuitarProReader.entitlements"),
      "entitlements missing hardened-runtime audio-input")
check("AVCaptureDevice.requestAccess(for: .audio)" in live,
      "LiveAudio missing microphone requestAccess")
check("ENABLE_HARDENED_RUNTIME[sdk=macosx*]\" = YES"
      in read("GuitarProReader.xcodeproj/project.pbxproj"),
      "hardened runtime setting changed; recheck entitlements")

if errors:
    print("check_audio_devices: FAIL")
    for e in errors:
        print(" -", e)
    sys.exit(1)
print("check_audio_devices: OK "
      "(alignment scenarios + aggregate/bind/restart anchors)")
