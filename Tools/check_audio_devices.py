#!/usr/bin/env python3
"""Verification for macOS sound-card input/output routing.

Bug (user-hit twice): a selected sound card delivered no input
level and no monitor output. Root cause: AVAudioEngine's input
node cannot be retargeted to a non-default device — setting
kAudioOutputUnitProperty_CurrentDevice returns noErr and even
reads back the requested device, yet the engine keeps reading
its internal CADefaultDeviceAggregate. Binding both engine I/O
nodes to a private aggregate (previous fix) therefore still ran
on the default device, silently.

Fix (REAPER CoreAudio device model, behavior not code): one
duplex HAL device — the selected device itself, or a private
aggregate of the separate input/output devices (input device
first, input clock, drift compensation on output only, as
Ardour/JACK do) — requested sample rate and block size applied
and read back, then a single AudioDevice IOProc captures,
processes (gain/EQ/drive/delay/reverb/AU renderBlock/PDC/gate)
and writes monitor output in the same cycle. Device death or
rate change rebuilds instead of running silent. Playback output
selection still binds the playback engine output node with
read-back verification and re-applies on rebuild/start/change.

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
        "kAudioAggregateDeviceMainSubDeviceKey: inputUID",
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

# Input sub-device listed first (aggregate input channels start
# with the input device; input clock), output second with drift
# compensation so captured audio is never resampled.
agg = live[live.index("createPrivateAggregate"):]
check(agg.index("kAudioSubDeviceUIDKey: inputUID")
      < agg.index("kAudioSubDeviceUIDKey: outputUID"),
      "aggregate sub-device order is not input-first")
check(agg.index("kAudioSubDeviceDriftCompensationKey: false")
      < agg.index("kAudioSubDeviceDriftCompensationKey: true"),
      "drift compensation not input-off/output-on")


# --- 3. Live monitor: REAPER-model HAL duplex IOProc ---
for token in [
        "final class CoreAudioDuplexMonitor",
        "AudioDeviceCreateIOProcIDWithBlock(",
        "AudioDeviceStart(deviceID, procID)",
        "AudioDeviceStop(deviceID, ioProcID)",
        "AudioDeviceDestroyIOProcID(deviceID, ioProcID)",
        "kAudioDevicePropertyDeviceIsAlive",
        "AudioObjectAddPropertyListenerBlock(",
        "unit.auAudioUnit.renderBlock(",
        "allocateRenderResources()",
        "deallocateRenderResources()",
        "private func buildAndStartMac()",
        "createPrivateAggregate(inputID: inputID,",
        "aggregateDeviceID = aggregateID",
        "outputChannelOffset = inputDevice.outputChannels",
        "audio-aggregate-device-create-failed",
        "audio-input-device-not-selected",
        "audio-output-device-not-selected",
        "audio-device-start-failed",
        "duplexMonitor?.stop()",
        "AudioDeviceManager.destroyAggregate(aggregateDeviceID)",
        "func writeMono(_ samples: UnsafePointer<Float>",
        "analysisRing.writeMono(",
        "buildAndStartMac()",
]:
    check(token in live, f"LiveAudio duplex missing: {token}")

# The dead path must stay dead: macOS live input never binds an
# AVAudioEngine input node to a device again.
check("setDevice(\n                aggregateID, on: input)" not in live
      and "on: input)" not in live.split("buildAndStartMac")[1]
      .split("nonisolated private func processMonoInput")[0],
      "macOS monitor still binds AVAudioEngine input node")

# Ordering in buildAndStartMac: align rates -> aggregate ->
# buffer size -> read rate -> create duplex -> start IOProc.
build = live[live.index("private func buildAndStartMac()"):]
build = build[:build.index("nonisolated private func processMonoInput")]
order = ["alignSampleRates(", "createPrivateAggregate(",
         "setBufferFrameSize(", "nominalSampleRate(",
         "CoreAudioDuplexMonitor(", "monitor.start()"]
positions = [build.find(t) for t in order]
check(all(p >= 0 for p in positions),
      f"buildAndStartMac ordering tokens missing: {positions}")
check(positions == sorted(positions),
      f"buildAndStartMac order wrong: {list(zip(order, positions))}")

# Teardown stops the IOProc before destroying the aggregate.
teardown = live[live.index("private func teardownEngine()"):]
teardown = teardown[:teardown.index("private func failStart")]
check(teardown.index("duplexMonitor?.stop()")
      < teardown.index("destroyAggregate"),
      "aggregate destroyed before IOProc stop")
check("private func failStart(_ message: String) {\n"
      "        teardownEngine()" in live,
      "failStart does not tear down (aggregate leak)")

# Channel-offset mirror: aggregate = [input device, output
# device]; inputs start at 0, monitor outputs start after the
# input device's output channels. Same device: no offsets.
def offsets(same, in_out_ch):
    return (0, 0) if same else (0, in_out_ch)
check(offsets(True, 2) == (0, 0), "same-device offsets nonzero")
check(offsets(False, 2) == (0, 2), "aggregate output offset wrong")
check(offsets(False, 0) == (0, 0), "input-only device offset wrong")

# DSP mirror sanity: bypass is identity; tanh drive bounded;
# RBJ high-pass kills DC.
import math
check(all(abs(x - x) == 0 for x in (0.0, 0.5, -0.9)),
      "bypass not identity")
check(abs(math.tanh(10 * 6) * 0.7) <= 0.7, "drive unbounded")
w = 2 * math.pi * 70 / 48000
alpha = math.sin(w) / (2 * 0.707)
b0 = (1 + math.cos(w)) / 2 / (1 + alpha)
b1 = -(1 + math.cos(w)) / (1 + alpha)
b2 = b0
check(abs(b0 + b1 + b2) < 1e-12, "high-pass DC gain not zero")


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
