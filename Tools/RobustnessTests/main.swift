// Robustness logic tests for GPCore (untrusted-input handling).
// Compiled together with the GPCore sources as one module:
//   swiftc -O Sources/GPCore/*.swift \
//       Tools/RobustnessTests/main.swift -o /tmp/robustness-tests
//   /tmp/robustness-tests
// Runs in the macOS CI job before the app build; also runnable
// anywhere a Swift toolchain exists. Exits non-zero on failure.

import Foundation

var failures = 0
var checks = 0
func check(_ condition: Bool, _ name: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(name)")
    }
}
func checkThrows(_ name: String, _ body: () throws -> Void) {
    checks += 1
    do {
        try body()
        failures += 1
        print("FAIL (no throw): \(name)")
    } catch {
        // expected
    }
}

// MARK: ZIP

// Round-trip without score.gpif returns every entry (also proves
// the central directory writer emits real method/sizes now).
do {
    let data = ZipArchive.archive(entries: [
        (name: "a.txt", data: Data("hello hello hello".utf8)),
        (name: "b.bin", data: Data([0, 1, 2, 3, 255, 254])),
    ])
    let entries = try ZipArchive.entries(in: data)
    check(entries.count == 2, "zip round-trip count")
    check(entries.first?.data == Data("hello hello hello".utf8),
          "zip round-trip content")
} catch {
    check(false, "zip round-trip threw \(error)")
}

// With score.gpif present, siblings are never decompressed.
do {
    let data = ZipArchive.archive(entries: [
        (name: "Content/score.gpif", data: Data("<GPIF/>".utf8)),
        (name: "audio/backing.mp3",
         data: Data(repeating: 7, count: 100_000)),
    ])
    let entries = try ZipArchive.entries(in: data)
    check(entries.count == 1
            && entries.first?.name == "Content/score.gpif",
          "zip only decompresses score.gpif")
} catch {
    check(false, "zip score-only threw \(error)")
}

/// Builds a minimal ZIP by hand so headers can lie (declared
/// sizes, entry counts) the way a hostile file would.
func craftZip(entries: [(name: String, payload: [UInt8],
                         declaredUncompressed: Int,
                         crcOverride: UInt32?)],
              declaredCount: Int? = nil) -> Data {
    var out = Data()
    var central = Data()
    func u16(_ v: Int, _ d: inout Data) {
        d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
    }
    func u32(_ v: Int, _ d: inout Data) {
        for shift in [0, 8, 16, 24] {
            d.append(UInt8((v >> shift) & 0xFF))
        }
    }
    for entry in entries {
        let name = [UInt8](entry.name.utf8)
        let crc = entry.crcOverride ?? CRC32.checksum(entry.payload)
        let offset = out.count
        u32(0x04034B50, &out); u16(20, &out); u16(0x800, &out)
        u16(0, &out); u16(0, &out); u16(0x21, &out)
        u32(Int(crc), &out); u32(entry.payload.count, &out)
        u32(entry.declaredUncompressed, &out)
        u16(name.count, &out); u16(0, &out)
        out.append(contentsOf: name)
        out.append(contentsOf: entry.payload)
        u32(0x02014B50, &central); u16(20, &central)
        u16(20, &central); u16(0x800, &central); u16(0, &central)
        u16(0, &central); u16(0x21, &central)
        u32(Int(crc), &central); u32(entry.payload.count, &central)
        u32(entry.declaredUncompressed, &central)
        u16(name.count, &central); u16(0, &central)
        u16(0, &central); u16(0, &central); u16(0, &central)
        u32(0, &central); u32(offset, &central)
        central.append(contentsOf: name)
    }
    let centralOffset = out.count
    out.append(central)
    u32(0x06054B50, &out); u16(0, &out); u16(0, &out)
    u16(declaredCount ?? entries.count, &out)
    u16(declaredCount ?? entries.count, &out)
    u32(central.count, &out); u32(centralOffset, &out); u16(0, &out)
    return out
}

// ZIP bomb: declared uncompressed size past the 256 MiB cap is
// refused before inflating.
checkThrows("zip bomb declared size") {
    _ = try ZipArchive.entries(in: craftZip(entries: [
        (name: "Content/score.gpif", payload: [1, 2, 3],
         declaredUncompressed: 300 * 1024 * 1024, crcOverride: nil),
    ]))
}
// A huge sibling entry does not block the score (not inflated).
do {
    let entries = try ZipArchive.entries(in: craftZip(entries: [
        (name: "Content/score.gpif",
         payload: [UInt8]("<GPIF/>".utf8),
         declaredUncompressed: 7, crcOverride: nil),
        (name: "audio/huge.bin", payload: [1],
         declaredUncompressed: 1_000_000_000, crcOverride: nil),
    ]))
    check(entries.count == 1, "zip huge sibling ignored")
} catch {
    check(false, "zip huge sibling threw \(error)")
}
// CRC mismatch is corruption, not silently accepted data.
checkThrows("zip crc mismatch") {
    _ = try ZipArchive.entries(in: craftZip(entries: [
        (name: "Content/score.gpif", payload: [1, 2, 3, 4],
         declaredUncompressed: 4, crcOverride: 0xDEADBEEF),
    ]))
}
// Size mismatch (header lies small) is corruption.
checkThrows("zip size mismatch") {
    _ = try ZipArchive.entries(in: craftZip(entries: [
        (name: "Content/score.gpif", payload: [1, 2, 3, 4],
         declaredUncompressed: 2, crcOverride: nil),
    ]))
}
// Entry-count cap.
checkThrows("zip entry count cap") {
    _ = try ZipArchive.entries(in: craftZip(entries: [
        (name: "Content/score.gpif", payload: [1],
         declaredUncompressed: 1, crcOverride: nil),
    ], declaredCount: ZipArchive.maxEntryCount + 1))
}

// MARK: GPIF extremes

func gpif(tempo: String = "120", time: String = "4/4",
          dots: String = "0", repeatCount: String = "2",
          masterBars: Bool = true) -> Data {
    let bars = masterBars ? """
        <MasterBars><MasterBar><Time>\(time)</Time>
        <Repeat><Start/><End count="\(repeatCount)"/></Repeat>
        <Bars>0</Bars></MasterBar></MasterBars>
        """ : "<MasterBars></MasterBars>"
    let xml = """
    <GPIF><Score><Title>T</Title></Score>
    <MasterTrack><Automations><Automation>
    <Type>Tempo</Type><Value>\(tempo) 2</Value>
    </Automation></Automations></MasterTrack>
    <Tracks><Track><Name>Guitar</Name></Track></Tracks>
    \(bars)
    <Bars><Bar id="0"><Voices>0</Voices></Bar></Bars>
    <Voices><Voice id="0"><Beats>0</Beats></Voice></Voices>
    <Beats><Beat id="0"><Rhythm ref="0"/><Notes>0</Notes></Beat></Beats>
    <Rhythms><Rhythm id="0"><NoteValue>Quarter</NoteValue>
    <AugmentationDot count="\(dots)"/></Rhythm></Rhythms>
    <Notes><Note id="0"><Properties>
    <Property name="String"><String>0</String></Property>
    <Property name="Fret"><Fret>3</Fret></Property>
    </Properties></Note></Notes></GPIF>
    """
    return Data(xml.utf8)
}

do {
    let score = try GpifParser.parse(gpif(), sourceFormat: "test")
    check(score.measureCount == 1, "gpif minimal parses")
    check(score.tempo == 120, "gpif tempo")
} catch {
    check(false, "gpif minimal threw \(error)")
}
do {
    // dots = Int.max used to hang Beat.quarterNotes forever.
    let score = try GpifParser.parse(
        gpif(dots: "9223372036854775807"), sourceFormat: "test")
    let beat = score.tracks[0].measures[0].beats[0]
    check(beat.dots == 3, "gpif dots clamped to 3")
    check(beat.quarterNotes.isFinite && beat.quarterNotes < 2,
          "gpif dotted quarter finite")
} catch {
    check(false, "gpif dots threw \(error)")
}
do {
    let fast = try GpifParser.parse(gpif(tempo: "100000"),
                                    sourceFormat: "test")
    check(fast.tempo == 400, "gpif bpm clamped high")
    let slow = try GpifParser.parse(gpif(tempo: "1"),
                                    sourceFormat: "test")
    check(slow.tempo == 20, "gpif bpm clamped low")
    let odd = try GpifParser.parse(gpif(time: "12/8"),
                                   sourceFormat: "test")
    check(odd.tracks[0].measures[0].timeSignatureNumerator == 12
            && odd.tracks[0].measures[0]
                .timeSignatureDenominator == 8,
          "gpif 12/8 kept")
    let bad = try GpifParser.parse(gpif(time: "999/3"),
                                   sourceFormat: "test")
    check(bad.tracks[0].measures[0].timeSignatureNumerator == 4
            && bad.tracks[0].measures[0]
                .timeSignatureDenominator == 4,
          "gpif invalid time signature defaults")
    let repeatScore = try GpifParser.parse(
        gpif(repeatCount: "1000"), sourceFormat: "test")
    check(repeatScore.tracks[0].measures[0].repeatEndCount == 63,
          "gpif repeat clamped to 63")
} catch {
    check(false, "gpif extremes threw \(error)")
}
// Empty score is an error, not a blank document.
checkThrows("gpif empty score") {
    _ = try GpifParser.parse(gpif(masterBars: false),
                             sourceFormat: "test")
}
// XML depth cap (recursive-walk stack protection).
checkThrows("xml too deep") {
    var xml = "<GPIF>"
    for _ in 0..<300 { xml += "<A>" }
    for _ in 0..<300 { xml += "</A>" }
    xml += "</GPIF>"
    _ = try GpifParser.parse(Data(xml.utf8), sourceFormat: "test")
}

// MARK: Model / Codable clamps

check(Beat(dots: Int.max).dots == 3, "model dots clamp")
check(Beat(dots: Int.max).quarterNotes.isFinite,
      "model dotted quarters finite")
check(Measure(numerator: 999, denominator: 3,
              repeatEndCount: 1000).repeatEndCount == 63,
      "model repeat clamp")
check(Score(tempo: 1e12).tempo == 400, "model bpm clamp")
check(TempoPoint(quarter: -5, bpm: .nan).bpm == 120,
      "tempo point nan bpm")
do {
    let json = Data("""
    {"duration":4,"dots":999,"tupletNotes":999,
     "tupletInTimeOf":999,"isRest":true,"notes":[],
     "chordFrets":[],"chordBaseFret":999}
    """.utf8)
    let beat = try JSONDecoder().decode(Beat.self, from: json)
    check(beat.dots == 3 && beat.tupletNotes == 32,
          "codable beat clamps")
    let measureJSON = Data("""
    {"timeSignatureNumerator":999,"timeSignatureDenominator":3,
     "voices":[],"repeatStart":false,"repeatEndCount":1000,
     "alternateEndings":-1,"keySignature":99}
    """.utf8)
    let measure = try JSONDecoder().decode(Measure.self,
                                           from: measureJSON)
    check(measure.repeatEndCount == 63
            && measure.alternateEndings == 0
            && measure.keySignature == 7,
          "codable measure clamps")
} catch {
    check(false, "codable clamps threw \(error)")
}

// MARK: WAV RIFF limit + streaming

checkThrows("wav riff frame limit") {
    try WavWriter.checkFrameCount(WavWriter.maxFrames + 1)
}
do {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("robustness-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try WavWriter.StreamWriter(url: url,
                                            sampleRate: 44100)
    try writer.write(samples: [0, 0, 0.5, -0.5])
    try writer.write(samples: [1, -1])
    try writer.finish()
    let data = try Data(contentsOf: url)
    check(data.count == 44 + 3 * 4, "wav stream size")
    let riffSize = Int(data[4]) | (Int(data[5]) << 8)
        | (Int(data[6]) << 16) | (Int(data[7]) << 24)
    check(riffSize == 36 + 12, "wav stream riff size patched")
} catch {
    check(false, "wav stream threw \(error)")
}

// MARK: GPBank caps

do {
    let bank = GPBank(
        id: "b", name: "b", type: "", tuning: [], samples: [],
        entries: ["huge.ogg": GPBankEntry(
            offset: 0,
            size: UInt32(GPBankLoader.maxWaveBytes + 1))],
        fileURL: URL(fileURLWithPath: "/nonexistent/bank.gp7bank"))
    check(GPBankLoader.waveData(bank: bank, fileName: "huge.ogg")
            == nil,
          "gpbank oversize wave refused")
}

// MARK: PitchTracker reset/process

do {
    let tracker = PitchTracker()
    let rate = 48000.0
    let sine = (0..<8192).map {
        Float(sin(2 * Double.pi * 110 * Double($0) / rate) * 0.5)
    }
    _ = tracker.process(samples: sine, sampleRate: rate)
    tracker.reset()
    // Reset is queued on the state queue; the next process call
    // is ordered after it and must work normally.
    let frames = tracker.process(samples: sine, sampleRate: rate)
    check(!frames.isEmpty, "pitch tracker works after reset")
    check(tracker.process(samples: sine, sampleRate: .nan).isEmpty,
          "pitch tracker rejects nan rate")
    // Oversize chunk is truncated, not chewed hop by hop.
    let huge = [Float](repeating: 0.1, count: 1_000_000)
    let hugeFrames = tracker.process(samples: huge, sampleRate: rate)
    check(hugeFrames.count < 100,
          "pitch tracker backpressure truncates")
}

// MARK: TunerReadingStabilizer

do {
    var stabilizer = TunerReadingStabilizer()
    var time = 0.0
    func feed(_ midi: Double?, confidence: Double = 0.9,
              onset: Bool = false) -> TunerReading? {
        time += 128.0 / 24000.0
        let pitch = midi.map {
            DetectedPitch(midi: $0, frequency: 440, confidence: confidence)
        }
        return stabilizer.ingest(primary: pitch, isOnset: onset,
                                 streamTime: time,
                                 referenceFrequency: 440)
    }
    // Acquisition needs consistent confident frames.
    check(feed(40) == nil, "tuner does not show first frame")
    var reading: TunerReading?
    for _ in 0..<10 { reading = feed(40) }
    check(reading?.noteMidi == 40, "tuner locks onto E2")
    check(reading?.isInTune == true, "tuner in-tune latch")
    // Octave blip never reaches the display.
    _ = feed(52, confidence: 0.95)
    _ = feed(52, confidence: 0.95)
    check(feed(40)?.noteMidi == 40, "tuner ignores octave blip")
    // Boundary oscillation keeps the note name.
    for index in 0..<60 {
        reading = feed(index % 2 == 0 ? 40.44 : 40.52)
    }
    check(reading?.noteMidi == 40, "tuner note hysteresis")
    // Signal loss holds, fades, then expires (no blanking).
    for _ in 0..<90 { reading = feed(nil) }
    check(reading != nil && reading?.isHeld == true,
          "tuner holds last reading")
    for _ in 0..<400 { reading = feed(nil) }
    check(reading == nil, "tuner held reading expires")
    // Low-confidence noise never acquires.
    var noisy = TunerReadingStabilizer()
    var noisyReading: TunerReading?
    for index in 0..<50 {
        noisyReading = noisy.ingest(
            primary: DetectedPitch(midi: 35 + Double(index % 20),
                                   frequency: 100, confidence: 0.5),
            isOnset: false, streamTime: Double(index) * 0.01,
            referenceFrequency: 440)
    }
    check(noisyReading == nil, "tuner rejects low-confidence noise")
}

print("robustness: \(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("robustness: \(failures) FAILURES")
    exit(1)
}
