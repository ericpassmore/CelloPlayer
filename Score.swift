import Foundation

struct PlayerError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Note {
    let beat: Double
    var end: Double
    let midi: Double
    let name: String
    let measure: String

    var frequency: Double { 440 * pow(2, (midi - 69) / 12) }
}

struct MeasureSummary: Identifiable {
    let id: Int
    let number: String
    let clef: String
    let pitches: String
    let isPlayable: Bool
    let signatures: ScoreSignatures
}

struct MeasureOccurrence: Equatable {
    let id: Int
    let startBeat: Double
    let endBeat: Double
}

struct Part: Identifiable {
    let id: String
    let name: String
    let notes: [Note]
    let beats: Double
    let measures: [MeasureSummary]
    let warnings: [String]
    let timeline: [MeasureOccurrence]
    let notationXML: String

    func measureID(at beat: Double) -> Int? {
        var lower = 0
        var upper = timeline.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if timeline[middle].endBeat <= beat {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard timeline.indices.contains(lower), beat >= timeline[lower].startBeat else { return nil }
        return timeline[lower].id
    }

    func startBeat(forMeasure id: Int) -> Double? {
        timeline.first { $0.id == id }?.startBeat
    }
}

struct Score {
    let parts: [Part]
    let sourceSystems: [Int: [Int]]
    let musicXML: Data

    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        musicXML = data
        guard let root = document.rootElement(), root.name == "score-partwise" else {
            throw PlayerError("Choose a partwise MusicXML score or a sheet music PDF.")
        }
        let fields = root.child("identification")?.child("miscellaneous")?.elements(forName: "miscellaneous-field") ?? []
        let sheetPrefix = "source-sheet-"
        var systems = [Int: [Int]]()
        for field in fields {
            guard let name = field.attributeText("name"), name.hasPrefix(sheetPrefix),
                  let number = Int(name.dropFirst(sheetPrefix.count)), number > 0 else { continue }
            let values = (field.stringValue ?? "").split(whereSeparator: \.isWhitespace)
            let ids = values.compactMap { Int($0) }
            if !ids.isEmpty && ids.count == values.count { systems[number] = ids }
        }
        sourceSystems = systems
        let definitions = root.child("part-list")?.elements(forName: "score-part") ?? []
        let partElements = root.elements(forName: "part")
        parts = try partElements.enumerated().map { index, element in
            let id = element.attributeText("id") ?? "P\(index + 1)"
            let definition = definitions.first { $0.attributeText("id") == id }
            let names = [definition?.value("part-name"), definition?.child("score-instrument")?.value("instrument-name")]
                .compactMap { $0 }.filter { !$0.isEmpty }
            let name = names.first(where: { $0.localizedCaseInsensitiveContains("cello") }) ?? names.first ?? "Part \(index + 1)"
            let notation = Self.notationXML(root: root, part: element, definition: definition, id: id, name: name)
            return try Self.readPart(element, id: id, name: name, notationXML: notation)
        }.filter { !$0.measures.isEmpty }
        guard !parts.isEmpty else { throw PlayerError("The score contains no measures.") }
    }

    private static func notationXML(root: XMLElement, part: XMLElement, definition: XMLElement?, id: String, name: String) -> String {
        let score = XMLElement(name: "score-partwise")
        score.addAttribute(XMLNode.attribute(withName: "version", stringValue: root.attributeText("version") ?? "4.0") as! XMLNode)
        if let defaults = root.child("defaults")?.copy() as? XMLElement { score.addChild(defaults) }
        let partList = XMLElement(name: "part-list")
        let header = definition?.copy() as? XMLElement ?? XMLElement(name: "score-part")
        if header.attributeText("id") == nil {
            header.addAttribute(XMLNode.attribute(withName: "id", stringValue: id) as! XMLNode)
        }
        if header.child("part-name") == nil { header.addChild(XMLElement(name: "part-name", stringValue: name)) }
        partList.addChild(header)
        score.addChild(partList)
        if let body = part.copy() as? XMLElement {
            if body.attributeText("id") == nil {
                body.addAttribute(XMLNode.attribute(withName: "id", stringValue: id) as! XMLNode)
            }
            for (index, measure) in body.elements(forName: "measure").enumerated() {
                measure.removeAttribute(forName: "id")
                measure.addAttribute(XMLNode.attribute(withName: "id", stringValue: "cp-measure-\(index)") as! XMLNode)
                for (noteIndex, note) in measure.elements(forName: "note").enumerated() {
                    note.removeAttribute(forName: "id")
                    guard note.isEditableScoreEvent else { continue }
                    note.addAttribute(XMLNode.attribute(withName: "id", stringValue: "cp-event-\(index)-\(noteIndex)") as! XMLNode)
                }
                for attributes in measure.elements(forName: "attributes") {
                    for style in attributes.elements(forName: "measure-style") {
                        // Expand multimeasure rests so each written measure keeps its playback target.
                        style.child("multiple-rest")?.detach()
                        if style.children?.contains(where: { $0.kind == .element }) != true { style.detach() }
                    }
                }
            }
            score.addChild(body)
        }
        return score.xmlString
    }

    private struct WrittenNote {
        let note: Note
        let voice: String
        let staff: String
        let startsTie: Bool
        let stopsTie: Bool
    }

    private struct Measure {
        let notes: [WrittenNote]
        let beats: Double
        let repeatStart: Bool
        let repeatCount: Int?
    }

    private struct TieKey: Hashable {
        let voice: String
        let staff: String
        let midi: Double
    }

    private static func readPart(_ part: XMLElement, id: String, name: String, notationXML: String) throws -> Part {
        var divisions = 1.0
        var clefs = [String: String]()
        var signatures = SignatureState()
        var measures = [Measure]()
        var summaries = [MeasureSummary]()
        var skippedGrace = false
        var complexNavigation = false
        var skippedUnpitched = false
        let levels = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        for (index, measure) in part.elements(forName: "measure").enumerated() {
            signatures.beginMeasure()
            let number = measure.attributeText("number") ?? String(index + 1)
            var position = 0.0
            var end = 0.0
            var lastOnset: Double?
            var names = [String]()
            var staffClefs = [String]()
            var notes = [WrittenNote]()
            var repeatStart = false
            var repeatCount: Int?
            for item in (measure.children ?? []).compactMap({ $0 as? XMLElement }) {
                switch item.name {
                case "attributes":
                    signatures.read(item, afterMeasureStart: position > 0)
                    if let raw = item.value("divisions") {
                        guard let value = Double(raw), value.isFinite, value > 0 else {
                            throw PlayerError("Invalid duration units in measure \(number).")
                        }
                        divisions = value
                    }
                    for clef in item.elements(forName: "clef") {
                        let label = clefLabel(clef)
                        clefs[clef.attributeText("number") ?? "1"] = label
                        if !staffClefs.contains(label) { staffClefs.append(label) }
                    }
                case "backup", "forward":
                    let length = try duration(item, divisions: divisions, measure: number)
                    position += item.name == "backup" ? -length : length
                    guard position >= -0.000001 else { throw PlayerError("Invalid rhythmic position in measure \(number).") }
                    position = max(0, position)
                    end = max(end, position)
                    lastOnset = nil
                case "note":
                    if item.child("grace") != nil {
                        skippedGrace = true
                        continue
                    }
                    let length = try duration(item, divisions: divisions, measure: number)
                    let onset: Double
                    if item.child("chord") != nil, let lastOnset {
                        onset = lastOnset
                    } else {
                        onset = position
                        lastOnset = onset
                        position += length
                    }
                    end = max(end, onset + length)
                    guard item.child("rest") == nil, item.child("cue") == nil else { continue }
                    guard let pitch = item.child("pitch") else {
                        skippedUnpitched = true
                        continue
                    }
                    guard let step = pitch.value("step"), let level = levels[step],
                          let octave = Int(pitch.value("octave") ?? ""), (0...9).contains(octave),
                          let alter = Double(pitch.value("alter") ?? "0"), alter.isFinite, abs(alter) <= 12 else {
                        throw PlayerError("Invalid pitch in measure \(number).")
                    }
                    let staff = item.value("staff") ?? "1"
                    if let clef = clefs[staff], !staffClefs.contains(clef) { staffClefs.append(clef) }
                    let midi = Double((octave + 1) * 12 + level) + alter
                    let accidental = [ -2.0: "𝄫", -1.0: "♭", 0.0: "", 1.0: "♯", 2.0: "𝄪" ][alter]
                    let pitchName = accidental.map { "\(step)\($0)\(octave)" } ?? "\(step)\(octave) (\(alter) st)"
                    names.append(pitchName)
                    let note = Note(beat: onset, end: onset + length, midi: midi, name: pitchName, measure: number)
                    let tieTypes = item.elements(forName: "tie").compactMap { $0.attributeText("type") }
                    let notationTies = item.child("notations")?.elements(forName: "tied").compactMap { $0.attributeText("type") } ?? []
                    let ties = tieTypes.isEmpty ? notationTies : tieTypes
                    notes.append(WrittenNote(note: note, voice: item.value("voice") ?? "1", staff: staff,
                        startsTie: ties.contains("start") || ties.contains("continue"),
                        stopsTie: ties.contains("stop") || ties.contains("continue")))
                case "barline":
                    if item.child("ending") != nil { complexNavigation = true }
                    if let repeatMark = item.child("repeat") {
                        if repeatMark.attributeText("direction") == "forward" { repeatStart = true }
                        if repeatMark.attributeText("direction") == "backward" {
                            repeatCount = min(16, max(1, Int(repeatMark.attributeText("times") ?? "") ?? 2))
                        }
                    }
                case "direction", "sound":
                    let sound = item.name == "sound" ? item : item.child("sound")
                    if let sound, ["dacapo", "dalsegno", "tocoda", "fine"].contains(where: { sound.attributeText($0) != nil }) {
                        complexNavigation = true
                    }
                default: break
                }
            }
            let label = (staffClefs.isEmpty ? Array(Set(clefs.values)).sorted() : staffClefs).joined(separator: " → ")
            summaries.append(MeasureSummary(id: index, number: number, clef: label.isEmpty ? "—" : label,
                pitches: names.isEmpty ? "—" : names.joined(separator: "  "), isPlayable: end > 0, signatures: signatures.currentMeasure))
            measures.append(Measure(notes: notes, beats: end, repeatStart: repeatStart, repeatCount: repeatCount))
        }
        var warnings = [String]()
        if skippedGrace { warnings.append("Grace notes are omitted.") }
        if skippedUnpitched { warnings.append("Unpitched notes are omitted.") }
        if complexNavigation { warnings.append("Alternate endings and score jumps are played in printed order.") }
        var events = [Note]()
        var ties = [TieKey: Int]()
        var offset = 0.0
        var timeline = [MeasureOccurrence]()
        var regionStart = 0
        var order = [Int]()
        for (index, measure) in measures.enumerated() {
            if measure.repeatStart { regionStart = index }
            order.append(index)
            if let count = measure.repeatCount, !complexNavigation {
                for _ in 1..<count { order.append(contentsOf: regionStart...index) }
                regionStart = index + 1
            }
        }
        for index in order {
            let nextOffset = offset + measures[index].beats
            if nextOffset > offset {
                timeline.append(MeasureOccurrence(id: index, startBeat: offset, endBeat: nextOffset))
            }
            for written in measures[index].notes {
                let source = written.note
                let key = TieKey(voice: written.voice, staff: written.staff, midi: source.midi)
                let prior = ties.removeValue(forKey: key)
                let start = offset + source.beat
                let end = offset + source.end
                let destination: Int
                if written.stopsTie, let prior, abs(events[prior].end - start) < 0.000001 {
                    events[prior].end = end
                    destination = prior
                } else {
                    destination = events.count
                    events.append(Note(beat: start, end: end, midi: source.midi, name: source.name, measure: source.measure))
                }
                if written.startsTie { ties[key] = destination }
            }
            offset = nextOffset
        }
        return Part(id: id, name: name, notes: events, beats: offset, measures: summaries, warnings: warnings, timeline: timeline, notationXML: notationXML)
    }

    private static func duration(_ item: XMLElement, divisions: Double, measure: String) throws -> Double {
        guard let duration = Double(item.value("duration") ?? ""), duration.isFinite, duration > 0,
              (duration / divisions).isFinite else {
            throw PlayerError("Couldn’t read a note or rest duration in measure \(measure).")
        }
        return duration / divisions
    }

    private static func clefLabel(_ clef: XMLElement) -> String {
        switch (clef.value("sign"), clef.value("line")) {
        case ("F", "4"), ("F", nil): return "Bass"
        case ("C", "4"): return "Tenor"
        case ("C", "3"): return "Alto"
        case ("G", "2"), ("G", nil): return "Treble"
        case (let sign?, let line?): return "\(sign) clef, line \(line)"
        case (let sign?, nil): return "\(sign) clef"
        default: return "Clef unknown"
        }
    }
}

extension XMLElement {
    var isEditableScoreEvent: Bool {
        child("duration") != nil && child("grace") == nil && child("cue") == nil &&
        (child("pitch") != nil || child("rest") != nil)
    }

    func child(_ name: String) -> XMLElement? { elements(forName: name).first }
    func value(_ name: String) -> String? { child(name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
    func attributeText(_ name: String) -> String? { attribute(forName: name)?.stringValue }
}
