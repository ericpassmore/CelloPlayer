import Foundation

struct EventLocation: Equatable {
    let measure: Int
    let event: Int
}

enum PitchStep: String, CaseIterable {
    case c = "C", d = "D", e = "E", f = "F", g = "G", a = "A", b = "B"
}

struct EditablePitch: Equatable {
    var step: PitchStep
    var alteration: Double
    var octave: Int

    static let middleC = EditablePitch(step: .c, alteration: 0, octave: 4)

    var label: String {
        let symbols = [-2.0: "𝄫", -1.0: "♭", 0.0: "", 1.0: "♯", 2.0: "𝄪"]
        if let symbol = symbols[alteration] { return "\(step.rawValue)\(symbol)\(octave)" }
        return "\(step.rawValue)\(octave) (\(alteration) semitones)"
    }
}

enum NoteLength: String, CaseIterable, Identifiable {
    case whole, half, quarter, eighth
    case sixteenth = "16th", thirtySecond = "32nd", sixtyFourth = "64th"

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var beats: Double {
        switch self {
        case .whole: return 4
        case .half: return 2
        case .quarter: return 1
        case .eighth: return 0.5
        case .sixteenth: return 0.25
        case .thirtySecond: return 0.125
        case .sixtyFourth: return 0.0625
        }
    }
}

struct NotatedLength: Equatable {
    let type: NoteLength
    let dots: Int

    var beats: Double { type.beats * (2 - pow(0.5, Double(dots))) }
    static let quarter = NotatedLength(type: .quarter, dots: 0)

    static func matching(_ beats: Double) -> NotatedLength? {
        for type in NoteLength.allCases {
            for dots in 0...2 {
                let candidate = NotatedLength(type: type, dots: dots)
                if abs(candidate.beats - beats) < 0.000001 { return candidate }
            }
        }
        return nil
    }
}

struct EventValue {
    let pitch: EditablePitch? // nil represents a rest
    let length: NotatedLength? // nil preserves an existing event's written duration
}

struct EditableEvent {
    let measureNumber: String
    let pitch: EditablePitch?
    let durationBeats: Double
    let isInChord: Bool
    let isLastTimedEvent: Bool
}

enum EventPlacement { case before, after }

enum EventEdit {
    case replace(EventValue)
    case insert(EventValue, EventPlacement)
    case delete
}

extension Score {
    func event(in partID: String, at location: EventLocation) throws -> EditableEvent {
        let context = try EditContext(data: musicXML, partID: partID, location: location)
        let beats = try context.beats(of: context.note)
        return EditableEvent(measureNumber: context.measure.attributeText("number") ?? String(location.measure + 1),
                             pitch: try Self.readEditablePitch(context.note), durationBeats: beats,
                             isInChord: context.head !== context.tail, isLastTimedEvent: context.timedNotes.count == 1)
    }

    func editing(_ edit: EventEdit, in partID: String, at location: EventLocation) throws -> Score {
        let context = try EditContext(data: musicXML, partID: partID, location: location)
        switch edit {
        case .replace(let value):
            if value.length == nil, try Self.readEditablePitch(context.note) == value.pitch { return self }
            try Self.replace(context, with: value)
        case .insert(let value, let placement): try Self.insert(context, value: value, placement: placement)
        case .delete: try Self.delete(context)
        }
        return try Score(data: context.document.xmlData)
    }

    private static func readEditablePitch(_ note: XMLElement) throws -> EditablePitch? {
        if note.child("rest") != nil { return nil }
        guard let pitch = note.child("pitch"), let step = PitchStep(rawValue: pitch.value("step") ?? ""),
              let octave = Int(pitch.value("octave") ?? ""), let alter = Double(pitch.value("alter") ?? "0") else {
            throw PlayerError("This symbol has no editable written pitch.")
        }
        return EditablePitch(step: step, alteration: alter, octave: octave)
    }

    private static func replace(_ context: EditContext, with value: EventValue) throws {
        let note = context.note
        let previousPitch = try readEditablePitch(note)
        let oldBeats = try context.beats(of: note)
        let chord = context.chord
        if chord.count > 1, value.pitch == nil {
            throw PlayerError("A chord tone can be deleted or changed to another pitch. Use Insert to add a separate rest.")
        }
        if note !== context.head, let length = value.length, length.beats > (try context.beats(of: context.head)) + 0.000001 {
            throw PlayerError("A chord tone can’t last longer than the chord’s first note.")
        }
        if let length = value.length { try context.prepareUnits(for: length, beside: note) }
        if previousPitch != value.pitch || (note !== context.head && value.length != nil) {
            clearTies(on: note, in: context.part)
        }
        if previousPitch != value.pitch {
            try writePitch(value.pitch, to: note)
            if value.pitch != nil, previousPitch == nil, note.child("type") == nil,
               let inferred = NotatedLength.matching(oldBeats) {
                setWrittenLength(inferred, on: note)
            }
        }
        if let length = value.length {
            try context.writeLength(length, to: note, beside: note)
            if note === context.head {
                for member in chord.dropFirst() where try context.beats(of: member) > length.beats {
                    try context.writeLength(length, to: member, beside: member)
                }
                try context.preserveFollowingVoice(after: context.tail, addedBeats: length.beats - oldBeats)
            }
        }
    }

    private static func insert(_ context: EditContext, value: EventValue, placement: EventPlacement) throws {
        let anchor = placement == .before ? context.head : context.tail
        let length = value.length ?? .quarter
        try context.prepareUnits(for: length, beside: anchor)
        let note = XMLElement(name: "note")
        for name in ["voice", "staff"] {
            if let element = context.note.child(name)?.copy() as? XMLNode { note.addChild(element) }
        }
        try writePitch(value.pitch, to: note)
        try context.writeLength(length, to: note, beside: anchor)
        if let rest = anchor.child("rest"), rest.attributeText("measure") == "yes" {
            rest.removeAttribute(forName: "measure")
            if anchor.child("type") == nil, let original = NotatedLength.matching(try context.beats(of: anchor)) {
                setWrittenLength(original, on: anchor)
            }
        }
        try context.preserveFollowingVoice(after: anchor, addedBeats: length.beats)
        let edgeTie = placement == .before ? "stop" : "start"
        for member in context.chord { clearTies(on: member, in: context.part, edge: edgeTie) }
        context.measure.insertChild(note, at: anchor.index + (placement == .after ? 1 : 0))
    }

    private static func delete(_ context: EditContext) throws {
        let note = context.note
        let beats = try context.beats(of: note)
        clearTies(on: note, in: context.part)
        if context.timedNotes.count == 1 {
            if note.child("rest") != nil {
                throw PlayerError("This bar needs a note or rest as an editing anchor. Insert another symbol first.")
            }
            try writePitch(nil, to: note)
            return
        }
        if note === context.head {
            var longest: (note: XMLElement, beats: Double)?
            for member in context.chord.dropFirst() {
                let duration = try context.beats(of: member)
                if longest == nil || duration > longest!.beats { longest = (member, duration) }
            }
            try context.preserveFollowingVoice(after: context.tail, addedBeats: (longest?.beats ?? 0) - beats)
            if let promoted = longest?.note {
                promoted.child("chord")?.detach()
                promoted.detach()
                context.measure.insertChild(promoted, at: note.index)
            }
        }
        note.detach()
    }

    private static func writePitch(_ value: EditablePitch?, to note: XMLElement) throws {
        for name in ["pitch", "unpitched", "rest", "accidental"] { note.child(name)?.detach() }
        if let value {
            guard (0...9).contains(value.octave), value.alteration.isFinite, abs(value.alteration) <= 12 else {
                throw PlayerError("Enter a pitch from octave 0 to 9 with a valid accidental.")
            }
            let pitch = XMLElement(name: "pitch")
            pitch.addChild(XMLElement(name: "step", stringValue: value.step.rawValue))
            if value.alteration != 0 { pitch.addChild(XMLElement(name: "alter", stringValue: number(value.alteration))) }
            pitch.addChild(XMLElement(name: "octave", stringValue: String(value.octave)))
            insertInNoteOrder(pitch, into: note)
            let names = [-2.0: "flat-flat", -1.0: "flat", 0.0: "natural", 1.0: "sharp", 2.0: "double-sharp"]
            if let accidental = names[value.alteration] {
                insertInNoteOrder(XMLElement(name: "accidental", stringValue: accidental), into: note)
            }
        } else {
            note.child("stem")?.detach()
            note.child("notehead")?.detach()
            insertInNoteOrder(XMLElement(name: "rest"), into: note)
        }
    }

    private static func setWrittenLength(_ length: NotatedLength, on note: XMLElement) {
        for name in ["type", "dot", "time-modification", "beam"] {
            for child in note.elements(forName: name) { child.detach() }
        }
        note.child("rest")?.removeAttribute(forName: "measure")
        for notations in note.elements(forName: "notations") {
            for bracket in notations.elements(forName: "tuplet") { bracket.detach() }
        }
        insertInNoteOrder(XMLElement(name: "type", stringValue: length.type.rawValue), into: note)
        for _ in 0..<length.dots { insertInNoteOrder(XMLElement(name: "dot"), into: note) }
    }

    private static func insertInNoteOrder(_ element: XMLElement, into note: XMLElement) {
        let order = ["grace", "cue", "chord", "pitch", "unpitched", "rest", "duration", "tie", "instrument", "footnote", "level",
                     "voice", "type", "dot", "accidental", "time-modification", "stem", "notehead", "notehead-text", "staff", "beam",
                     "notations", "lyric", "play", "listen"]
        let rank = order.firstIndex(of: element.name ?? "") ?? order.count
        let next = note.childElements.first { child in (order.firstIndex(of: child.name ?? "") ?? order.count) > rank }
        note.insertChild(element, at: next?.index ?? note.childCount)
    }

    private static func clearTies(on note: XMLElement, in part: XMLElement, edge: String? = nil) {
        let links = edge.map { [$0] } ?? ["start", "stop"]
        guard links.contains(where: { hasTie(note, type: $0) }) else { return }
        let events = part.elements(forName: "measure").flatMap { $0.elements(forName: "note") }
        if let index = events.firstIndex(where: { $0 === note }) {
            let sameVoice: (XMLElement) -> Bool = {
                ($0.value("voice") ?? "1") == (note.value("voice") ?? "1") &&
                ($0.value("staff") ?? "1") == (note.value("staff") ?? "1") && $0.child("grace") == nil
            }
            for link in links where hasTie(note, type: link) {
                let partner = link == "start" ? events.dropFirst(index + 1).first(where: sameVoice)
                    : events.prefix(index).reversed().first(where: sameVoice)
                if let partner, let pitch = try? readEditablePitch(note), (try? readEditablePitch(partner)) == pitch {
                    removeTie(partner, type: link == "start" ? "stop" : "start")
                }
                removeTie(note, type: link)
            }
        }
    }

    private static func hasTie(_ note: XMLElement, type: String) -> Bool {
        tieElements(note).contains { $0.attributeText("type") == type }
    }

    private static func removeTie(_ note: XMLElement, type: String) {
        for tie in tieElements(note) where tie.attributeText("type") == type { tie.detach() }
    }

    private static func tieElements(_ note: XMLElement) -> [XMLElement] {
        note.elements(forName: "tie") + note.elements(forName: "notations").flatMap { $0.elements(forName: "tied") }
    }

    private static func number(_ value: Double) -> String {
        if value.rounded() == value, let integer = Int(exactly: value) { return String(integer) }
        return String(value)
    }

    private struct EditContext {
        let document: XMLDocument
        let part: XMLElement
        let measure: XMLElement
        let note: XMLElement
        let chord: [XMLElement]
        let timedNotes: [XMLElement]
        var head: XMLElement { chord[0] }
        var tail: XMLElement { chord[chord.count - 1] }

        init(data: Data, partID: String, location: EventLocation) throws {
            document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
            let parts = document.rootElement()?.elements(forName: "part") ?? []
            guard let chosenPart = parts.enumerated().first(where: { ($0.element.attributeText("id") ?? "P\($0.offset + 1)") == partID })?.element else {
                throw PlayerError("The selected part is no longer available.")
            }
            part = chosenPart
            let measures = part.elements(forName: "measure")
            guard measures.indices.contains(location.measure) else { throw PlayerError("The selected measure is no longer available.") }
            measure = measures[location.measure]
            let notes = measure.elements(forName: "note")
            guard notes.indices.contains(location.event) else { throw PlayerError("The selected symbol is no longer available.") }
            note = notes[location.event]
            guard note.isEditableScoreEvent else {
                throw PlayerError("Select an ordinary note or rest to edit its pitch and timing.")
            }
            timedNotes = notes.filter { $0.child("duration") != nil }
            var first = location.event
            while first > 0, notes[first].child("chord") != nil { first -= 1 }
            var last = location.event
            while last + 1 < notes.count, notes[last + 1].child("chord") != nil { last += 1 }
            chord = Array(notes[first...last])
        }

        func divisions(at element: XMLElement) -> Double {
            var value = 1.0
            for bar in part.elements(forName: "measure") {
                for item in bar.childElements {
                    if item === element { return value }
                    if item.name == "attributes", let explicit = Double(item.value("divisions") ?? "") { value = explicit }
                }
            }
            return value
        }

        func beats(of element: XMLElement) throws -> Double {
            guard let duration = Double(element.value("duration") ?? ""), duration.isFinite, duration > 0 else {
                throw PlayerError("The selected symbol has an invalid duration.")
            }
            return duration / divisions(at: element)
        }

        func prepareUnits(for length: NotatedLength, beside anchor: XMLElement) throws {
            guard (0...2).contains(length.dots) else { throw PlayerError("Choose up to two augmentation dots.") }
            let requested = divisions(at: anchor) * length.beats
            var factor = 1.0
            while factor < 128, abs(requested * factor - (requested * factor).rounded()) > 0.000001 { factor *= 2 }
            guard abs(requested * factor - (requested * factor).rounded()) <= 0.000001 else {
                throw PlayerError("This score uses an unusual duration grid. Choose a longer note value.")
            }
            if factor == 1 { return }
            let lengths = try part.nodes(forXPath: ".//divisions | .//duration | .//offset | .//note/@attack | .//note/@release | .//grace/@make-time")
            let first = part.elements(forName: "measure").first
            let firstTimed = part.elements(forName: "measure").flatMap(\.childElements).first { ["note", "backup", "forward"].contains($0.name) }
            let initialBeforeTimed = firstTimed.map { timed in
                let initialAttributes = part.elements(forName: "measure").flatMap(\.childElements).prefix { $0 !== timed }
                return initialAttributes.contains { $0.name == "attributes" && $0.child("divisions") != nil }
            } ?? false
            for node in lengths {
                if let text = node.stringValue, let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    node.stringValue = number(value * factor)
                }
            }
            if !initialBeforeTimed, let first {
                let attributes = XMLElement(name: "attributes")
                attributes.addChild(XMLElement(name: "divisions", stringValue: number(factor)))
                first.insertChild(attributes, at: 0)
            }
        }

        func writeLength(_ length: NotatedLength, to note: XMLElement, beside anchor: XMLElement) throws {
            let units = length.beats * divisions(at: anchor)
            guard units.isFinite, units >= 0.5 else { throw PlayerError("The note duration is outside the supported range.") }
            note.child("duration")?.detach()
            insertInNoteOrder(XMLElement(name: "duration", stringValue: number(units.rounded())), into: note)
            setWrittenLength(length, on: note)
        }

        func preserveFollowingVoice(after anchor: XMLElement, addedBeats change: Double) throws {
            guard abs(change) > 0.000001,
                  let rewind = measure.childElements.first(where: { $0.index > anchor.index && $0.name == "backup" }) else { return }
            let adjusted = try (beats(of: rewind) + change) * divisions(at: rewind)
            if adjusted > 0.000001 {
                rewind.child("duration")?.stringValue = number(adjusted)
            } else if adjusted < -0.000001 {
                let forward = XMLElement(name: "forward")
                forward.addChild(XMLElement(name: "duration", stringValue: number(-adjusted)))
                measure.insertChild(forward, at: rewind.index)
                rewind.detach()
            } else {
                rewind.detach()
            }
        }
    }
}

private extension XMLElement {
    var childElements: [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement } }
}
