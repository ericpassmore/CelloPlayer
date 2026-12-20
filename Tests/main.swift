import AVFoundation
import Foundation

func samples(in wave: Data) -> [Int16] {
    wave.withUnsafeBytes { bytes in
        stride(from: 44, to: bytes.count, by: 2).map {
            Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))
        }
    }
}

func frequency(_ samples: [Int16], from start: Double, to end: Double) -> Double {
    let first = Int(start * Double(Synth.sampleRate))
    let last = Int(end * Double(Synth.sampleRate))
    var crossings = [Double]()
    for index in (first + 1)..<last where samples[index - 1] < 0 && samples[index] >= 0 {
        let before = Double(samples[index - 1])
        let after = Double(samples[index])
        crossings.append(Double(index - 1) - before / (after - before))
    }
    precondition(crossings.count > 2)
    return Double(crossings.count - 1) * Double(Synth.sampleRate) / (crossings.last! - crossings.first!)
}

let args = CommandLine.arguments
let score = try Score(url: URL(fileURLWithPath: args[1]))
let cello = score.parts[0]
precondition(cello.name == "Cello")
precondition(cello.measures.map(\.clef) == ["Bass", "Tenor"])
precondition(cello.notes.map(\.midi) == [36, 53, 54, 60, 61])
precondition(cello.notes.map(\.beat) == [0, 1, 3, 5, 6.5])
precondition(cello.notes.map(\.end) == [1, 2, 5, 6.5, 7])
precondition(cello.timeline == [MeasureOccurrence(id: 0, startBeat: 0, endBeat: 4),
                               MeasureOccurrence(id: 1, startBeat: 4, endBeat: 8)])
precondition(cello.startBeat(forMeasure: 1) == 4)
precondition(cello.measureID(at: 2.5) == 0) // Rest
precondition(cello.measureID(at: 4) == 1) // Tie crossing the barline
precondition(cello.measureID(at: 7.5) == 1) // Final rest
precondition(cello.measureID(at: 8) == nil)

func verifyRepeats(_ fixture: URL) throws {
    let xml = try String(contentsOf: fixture, encoding: .utf8)
        .replacingOccurrences(of: "<measure number=\"1\">", with: "<measure number=\"1\"><barline location=\"left\"><repeat direction=\"forward\"/></barline>")
        .replacingOccurrences(of: "</measure>\n  </part>", with: "<barline location=\"right\"><repeat direction=\"backward\"/></barline></measure>\n  </part>")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("CelloPlayer-\(UUID()).musicxml")
    try xml.write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let part = try Score(url: file).parts[0]
    precondition(part.timeline.map(\.id) == [0, 1, 0, 1])
    precondition(part.timeline.map(\.startBeat) == [0, 4, 8, 12])
    precondition(part.measureID(at: 8) == 0)
    precondition(part.measureID(at: 12) == 1)
    precondition(part.startBeat(forMeasure: 1) == 4)
}
try verifyRepeats(URL(fileURLWithPath: args[1]))
let wave = try Synth.wave(part: cello, bpm: 120)
let player = try AVAudioPlayer(data: wave)
let slow = try Synth.wave(part: cello, bpm: 60)
let slowPlayer = try AVAudioPlayer(data: slow)
precondition(player.duration == 4)
precondition(slowPlayer.duration == 8)
let signal = samples(in: wave)
for (note, expected) in zip(cello.notes, [65.406391, 174.614116, 184.997211, 261.625565, 277.182631]) {
    let start = note.beat / 2 + 0.04
    let end = note.end / 2 - 0.04
    let measured = frequency(signal, from: start, to: end)
    precondition(abs(measured - expected) < 0.05, "\(note.name) measured \(measured) Hz")
}
precondition(signal[32_000..<48_000].allSatisfy { $0 == 0 })
precondition(signal[112_000..<128_000].allSatisfy { $0 == 0 })
print("PASS: MusicXML pitches, clefs, note timing, tie, rests, PCM pitch, 120/60 BPM, and measure positions through rests, ties, and repeats")

let notationFixture = URL(fileURLWithPath: args[1]).deletingLastPathComponent().appendingPathComponent("Notation.musicxml")
let notation = try Score(url: notationFixture).parts[0]
precondition(notation.measures.map(\.clef) == ["Bass", "Tenor", "Treble"])
precondition(notation.measures.map(\.signatures.key) == ["B♭ major (2 flats)", "B♭ major (2 flats)", "1 sharp"])
precondition(notation.measures.map(\.signatures.time) == ["4/4 (common time)", "(3+2)/8", "(3+2)/8"])
precondition(cello.measures.allSatisfy { $0.signatures.key == "Not detected" && $0.signatures.time == "4/4" })
let printable = try XMLDocument(xmlString: notation.notationXML)
let ids = try printable.nodes(forXPath: "/score-partwise/part/measure/@id").compactMap(\.stringValue)
precondition(ids == ["cp-measure-0", "cp-measure-1", "cp-measure-2"])
print("PASS: clef changes, key and time changes and inheritance, and stable IDs for the rendered score")

func verifyCorrections(_ original: Score) throws {
    let partID = original.parts[0].id
    let g3 = EditablePitch(step: .g, alteration: 0, octave: 3)
    let a3 = EditablePitch(step: .a, alteration: 0, octave: 3)
    let originalBytes = original.musicXML
    let rest = try original.event(in: partID, at: EventLocation(measure: 0, event: 2))
    precondition(rest.pitch == nil && rest.durationBeats == 1)
    let changed = try original.editing(.replace(EventValue(pitch: g3, length: NotatedLength(type: .half, dots: 0))),
                                       in: partID, at: EventLocation(measure: 0, event: 1))
    let inserted = try changed.editing(.insert(EventValue(pitch: a3, length: NotatedLength(type: .eighth, dots: 0)), .before),
                                       in: partID, at: EventLocation(measure: 0, event: 2))
    let removed = try inserted.editing(.delete, in: partID, at: EventLocation(measure: 0, event: 0))
    let corrected = try Score(data: removed.musicXML).parts[0]
    precondition(original.musicXML == originalBytes && original.parts[0].notes[0].midi == 36)
    precondition(corrected.notes.map(\.midi) == [55, 57, 54, 60, 61])
    precondition(corrected.notes.map(\.beat) == [0, 2, 3.5, 5.5, 7])
    precondition(corrected.notes[2].end == 5.5)
    precondition(corrected.startBeat(forMeasure: 1) == 4.5 && corrected.beats == 8.5)
    let editedAudio = try Synth.wave(part: corrected, bpm: 120)
    let player = try AVAudioPlayer(data: editedAudio)
    precondition(player.duration == 4.25)
    let editedSamples = samples(in: editedAudio)
    precondition(abs(frequency(editedSamples, from: 0.1, to: 0.8) - 195.997718) < 0.05)
    precondition(editedSamples[40_000..<56_000].allSatisfy { $0 == 0 })

    let tiedPitch = EditablePitch(step: .f, alteration: 1, octave: 3)
    let longerTie = try original.editing(.replace(EventValue(pitch: tiedPitch, length: NotatedLength(type: .half, dots: 0))),
                                         in: partID, at: EventLocation(measure: 0, event: 3)).parts[0]
    let tiedNotes = longerTie.notes.filter { $0.midi == 54 }
    precondition(tiedNotes.count == 1 && tiedNotes[0].beat == 3 && tiedNotes[0].end == 6)

    let after = try original.editing(.insert(EventValue(pitch: nil, length: .quarter), .after),
                                     in: partID, at: EventLocation(measure: 0, event: 0))
    let addedRest = try after.event(in: partID, at: EventLocation(measure: 0, event: 1))
    precondition(addedRest.pitch == nil && addedRest.durationBeats == 1)
    precondition(after.parts[0].notes[1].beat == 2)
    let replacedRest = try original.editing(.replace(EventValue(pitch: g3, length: nil)),
                                            in: partID, at: EventLocation(measure: 0, event: 2))
    precondition(replacedRest.parts[0].notes.contains { $0.midi == 55 && $0.beat == 2 })
}

func verifyChordsAndVoices() throws {
    let xml = """
    <score-partwise version="4.0">
      <part-list><score-part id="P1"><part-name>Cello</part-name></score-part></part-list>
      <part id="P1"><measure number="1">
        <attributes><divisions>1</divisions></attributes>
        <note><pitch><step>C</step><octave>4</octave></pitch><duration>1</duration><voice>1</voice><type>quarter</type></note>
        <note><chord/><pitch><step>E</step><octave>4</octave></pitch><duration>1</duration><voice>1</voice><type>quarter</type></note>
        <note><pitch><step>D</step><octave>4</octave></pitch><duration>1</duration><voice>1</voice><type>quarter</type></note>
        <backup><duration>2</duration></backup>
        <note><pitch><step>G</step><octave>3</octave></pitch><duration>2</duration><voice>2</voice><type>half</type></note>
      </measure><measure number="2">
        <note><pitch><step>B</step><octave>3</octave></pitch><duration>1</duration><voice>1</voice><type>quarter</type></note>
      </measure></part>
    </score-partwise>
    """
    let original = try Score(data: Data(xml.utf8))
    let rest = EventValue(pitch: nil, length: NotatedLength(type: .eighth, dots: 0))
    let inserted = try original.editing(.insert(rest, .after), in: "P1", at: EventLocation(measure: 0, event: 1))
    let multi = inserted.parts[0]
    precondition(multi.notes.first { $0.midi == 64 }?.beat == 0)
    precondition(multi.notes.first { $0.midi == 62 }?.beat == 1.5)
    precondition(multi.notes.first { $0.midi == 55 }?.beat == 0)
    precondition(multi.notes.first { $0.midi == 59 }?.beat == 2.5)
    let editedDoc = try XMLDocument(data: inserted.musicXML)
    let grid = try editedDoc.nodes(forXPath: "//divisions | //backup/duration").compactMap(\.stringValue)
    precondition(grid == ["2", "5"])
    let promoted = try original.editing(.delete, in: "P1", at: EventLocation(measure: 0, event: 0)).parts[0]
    precondition(!promoted.notes.contains { $0.midi == 60 })
    precondition(promoted.notes.first { $0.midi == 64 }?.beat == 0)
    precondition(promoted.notes.first { $0.midi == 62 }?.beat == 1)
    precondition(promoted.notes.first { $0.midi == 55 }?.beat == 0)
    let afterDelete = try original.editing(.delete, in: "P1", at: EventLocation(measure: 1, event: 0))
    let anchor = try afterDelete.event(in: "P1", at: EventLocation(measure: 1, event: 0))
    precondition(anchor.pitch == nil && anchor.durationBeats == 1)
    let solo = try Score(data: Data(xml.replacingOccurrences(of: #"(?s)<measure number="1">.*?</measure>"#,
                                                             with: "", options: .regularExpression).utf8))
    let silent = try solo.editing(.delete, in: "P1", at: EventLocation(measure: 0, event: 0))
    let reopened = try Score(data: silent.musicXML)
    precondition(reopened.parts[0].notes.isEmpty && reopened.parts[0].beats == 1)
}

try verifyCorrections(score)
try verifyChordsAndVoices()
print("PASS: correct pitch and timing, insert on both sides, delete, reopen edits, preserve chords and other voices, and play corrected audio")

func verifyPDFStore(original: Score) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("CelloPlayer-PDF-test-\(UUID())")
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    let pdf = directory.appendingPathComponent("original.pdf")
    let renamed = directory.appendingPathComponent("same bytes.pdf")
    let bytes = Data("abc".utf8)
    try bytes.write(to: pdf)
    try files.copyItem(at: pdf, to: renamed)
    let signature = try PDFSignature(url: pdf)
    let renamedSignature = try PDFSignature(url: renamed)
    precondition(signature.value == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    precondition(signature == renamedSignature)

    let cache = directory.appendingPathComponent("scores")
    let current = PDFScoreStore(directory: cache)
    let reopened = PDFScoreStore(directory: cache)
    let noEntry = try current.load(signature, source: pdf)
    precondition(noEntry == nil)
    let movements = [
        Movement(id: 0, name: "Movement 1", score: original, measureRegions: [PDFMeasureRegion(
            pageIndex: 0, bounds: CGRect(x: 0.1, y: 0.3, width: 0.25, height: 0.1)), nil]),
        Movement(id: 1, name: "Movement 2", score: original, measureRegions: [])
    ]
    let previousScan = try current.saveScan(movements, signature: signature, source: pdf)
    precondition(previousScan == nil)
    let pitch = EditablePitch(step: .d, alteration: 0, octave: 2)
    let correction = try original.editing(.replace(EventValue(pitch: pitch, length: nil)), in: original.parts[0].id,
                                          at: EventLocation(measure: 0, event: 0))
    try current.saveCorrection(correction, replacing: original, for: 0, signature: signature)
    try reopened.saveCorrection(correction, replacing: original, for: 1, signature: signature)
    do {
        try current.saveCorrection(original, replacing: original, for: 0, signature: signature)
        preconditionFailure("A stale editor overwrote the same movement")
    } catch let error as PlayerError {
        precondition(error.localizedDescription.contains("newer saved corrections"))
    }
    let warm = try Recognition.open(renamed, using: nil, store: reopened)
    precondition(warm.savedPDF == signature && warm.saveWarning == nil)
    precondition(warm.movements.map { $0.score.musicXML } == [correction.musicXML, correction.musicXML])
    precondition(warm.movements[0].measureRegions == movements[0].measureRegions)
    let rescan = try current.saveScan(movements, signature: signature, source: pdf)
    precondition(rescan?[0].score.musicXML == correction.musicXML)
    try reopened.saveCorrection(original, replacing: correction, for: 0, signature: signature)
    let undone = try Recognition.open(pdf, using: nil, store: current)
    precondition(undone.movements.map { $0.score.musicXML } == [original.musicXML, correction.musicXML])

    try Data("abc changed".utf8).write(to: renamed)
    let changedSignature = try PDFSignature(url: renamed)
    precondition(changedSignature != signature)
    do {
        _ = try Recognition.open(renamed, using: nil, store: reopened)
        preconditionFailure("Different PDF contents used the previous scan")
    } catch let error as PlayerError {
        precondition(error.localizedDescription.contains("Audiveris is needed"))
    }

    let record = cache.appendingPathComponent(signature.value + ".json")
    let corrupted = Data("unreadable record".utf8)
    try corrupted.write(to: record)
    do {
        _ = try current.saveScan(movements, signature: signature, source: pdf)
        preconditionFailure("An unreadable score file was overwritten by a new scan")
    } catch is DecodingError {
        let kept = try Data(contentsOf: record)
        precondition(kept == corrupted)
    }
    do {
        _ = try Recognition.open(pdf, using: nil, store: reopened)
        preconditionFailure("An unreadable score file was treated as a cache hit")
    } catch let error as PlayerError {
        precondition(error.localizedDescription.contains("saved score couldn’t be read"))
    }
    print("PASS: SHA-256 identity, warm opens without Audiveris, isolated movement writes, persistent undo, stale-write checks, and preserved unreadable files")
}
try verifyPDFStore(original: score)

if args.count >= 4 {
    let engine = URL(fileURLWithPath: args[3])
    let pdf = URL(fileURLWithPath: args[2])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CelloPlayer-PDF-integration-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = directory.appendingPathComponent("scores")
    let store = PDFScoreStore(directory: cache)
    let cold = try Recognition.open(pdf, using: engine, store: store)
    let movements = cold.movements
    precondition(movements.count == 1)
    let demo = movements[0].score.parts[0]
    let regions = movements[0].measureRegions.compactMap { $0 }
    precondition(regions.count == 2 && regions.allSatisfy { $0.pageIndex == 0 })
    let barline = 322.0 / 612
    precondition(abs(regions[0].bounds.maxX - barline) < 0.015)
    precondition(abs(regions[1].bounds.minX - barline) < 0.015)
    precondition(regions[0].bounds.contains(CGPoint(x: 0.35, y: 0.59)))
    precondition(regions[1].bounds.contains(CGPoint(x: 0.70, y: 0.59)))
    precondition(demo.startBeat(forMeasure: 1) == 4)
    precondition(demo.measureID(at: 4) == 1)
    print("Recognized: \(demo.measures.map { "\($0.clef) \($0.pitches)" })")
    precondition(demo.measures.map(\.clef) == ["Bass", "Tenor"])
    precondition(demo.notes.map(\.midi) == [48, 50, 52, 53, 55, 57, 59, 60])
    precondition(demo.notes.map(\.beat) == (0..<8).map(Double.init))
    let demoWave = try Synth.wave(part: demo, bpm: 120)
    let demoAudio = try AVAudioPlayer(data: demoWave)
    precondition(demoAudio.duration == 4)
    let demoSignal = samples(in: demoWave)
    precondition(abs(frequency(demoSignal, from: 1.55, to: 1.94) - 174.614116) < 0.05)
    precondition(abs(frequency(demoSignal, from: 3.55, to: 3.94) - 261.625565) < 0.05)
    print("PASS: PDF to audio, bass fourth line F3 and tenor fourth line C4, and both measure bounds on the PDF")
    let correctedPitch = EditablePitch(step: .c, alteration: 1, octave: 3)
    let correctedLength = NotatedLength(type: .quarter, dots: 1)
    let correction = try movements[0].score.editing(.replace(EventValue(pitch: correctedPitch, length: correctedLength)),
                                                    in: demo.id, at: EventLocation(measure: 0, event: 0))
    guard let signature = cold.savedPDF else { fatalError("Audiveris scan was never saved") }
    try store.saveCorrection(correction, replacing: movements[0].score, for: movements[0].id, signature: signature)
    let renamed = directory.appendingPathComponent("Moved Clef Check.pdf")
    try FileManager.default.copyItem(at: pdf, to: renamed)
    let warm = try Recognition.open(renamed, using: nil, store: PDFScoreStore(directory: cache))
    precondition(warm.savedPDF == signature && warm.movements[0].name == "Moved Clef Check")
    precondition(warm.movements[0].score.musicXML == correction.musicXML)
    precondition(warm.movements[0].measureRegions == movements[0].measureRegions)
    let correctedPDF = warm.movements[0].score.parts[0]
    precondition(correctedPDF.notes[0].midi == 49 && correctedPDF.notes[0].end == 1.5)
    precondition(correctedPDF.notes[1].beat == 1.5 && correctedPDF.startBeat(forMeasure: 1) == 4.5)
    let correctedPDFWAV = try Synth.wave(part: correctedPDF, bpm: 120)
    let correctedPDFPlayer = try AVAudioPlayer(data: correctedPDFWAV)
    precondition(correctedPDFPlayer.duration == 4.25)
    precondition(abs(frequency(samples(in: correctedPDFWAV), from: 0.07, to: 0.67) - 138.591315) < 0.05)
    print("PASS: a renamed PDF reopened without Audiveris and kept its corrected pitch, timing, and PDF measure bounds")
}
