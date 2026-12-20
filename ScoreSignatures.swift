import Foundation

struct ScoreSignatures: Equatable {
    let key: String
    let time: String
}

struct SignatureState {
    private var keys = StaffValues(missing: "Not detected")
    private var times = StaffValues(missing: "Not detected")
    private var keysInMeasure = [String]()
    private var timesInMeasure = [String]()

    var currentMeasure: ScoreSignatures {
        ScoreSignatures(key: keysInMeasure.isEmpty ? keys.text : keysInMeasure.joined(separator: " → "),
                        time: timesInMeasure.isEmpty ? times.text : timesInMeasure.joined(separator: " → "))
    }

    mutating func beginMeasure() {
        keysInMeasure.removeAll(keepingCapacity: true)
        timesInMeasure.removeAll(keepingCapacity: true)
    }

    mutating func read(_ attributes: XMLElement, afterMeasureStart: Bool) {
        Self.update(attributes.elements(forName: "key"), text: Self.keyText,
                    afterMeasureStart: afterMeasureStart, state: &keys, changes: &keysInMeasure)
        Self.update(attributes.elements(forName: "time"), text: Self.timeText,
                    afterMeasureStart: afterMeasureStart, state: &times, changes: &timesInMeasure)
    }

    private struct StaffValues {
        let missing: String
        var shared: String?
        var individual = [Int: String]()

        var text: String {
            if individual.isEmpty { return shared ?? missing }
            let unique = Set(individual.values).union(shared.map { [$0] } ?? [])
            if unique.count == 1, let value = unique.first { return value }
            var values = individual.keys.sorted().map { "Staff \($0): \(individual[$0]!)" }
            if let shared { values.append("Other staves: \(shared)") }
            return values.joined(separator: "; ")
        }
    }

    private static func update(_ elements: [XMLElement], text: (XMLElement) -> String?, afterMeasureStart: Bool,
                               state: inout StaffValues, changes: inout [String]) {
        guard !elements.isEmpty else { return }
        let previous = state.text
        for element in elements {
            guard let description = text(element) else { continue }
            if let staff = Int(element.attributeText("number") ?? ""), staff > 0 {
                state.individual[staff] = description
            } else {
                state.shared = description
                state.individual.removeAll()
            }
        }
        let next = state.text
        if previous == next { return }
        if changes.isEmpty, afterMeasureStart { changes.append(previous) }
        if changes.last != next { changes.append(next) }
    }

    private static func keyText(_ key: XMLElement) -> String? {
        if let fifths = Int(key.value("fifths") ?? "") {
            let accidentals: String
            switch fifths {
            case 0: accidentals = "No sharps or flats"
            case 1: accidentals = "1 sharp"
            case -1: accidentals = "1 flat"
            case let n where n > 0: accidentals = "\(n) sharps"
            default: accidentals = "\(fifths.magnitude) flats"
            }
            guard let mode = key.value("mode"), !mode.isEmpty, mode != "none" else { return accidentals }
            if (-7...7).contains(fifths) {
                let major = ["C♭", "G♭", "D♭", "A♭", "E♭", "B♭", "F", "C", "G", "D", "A", "E", "B", "F♯", "C♯"]
                let minor = ["A♭", "E♭", "B♭", "F", "C", "G", "D", "A", "E", "B", "F♯", "C♯", "G♯", "D♯", "A♯"]
                if mode == "major" || mode == "minor" {
                    let tonic = (mode == "major" ? major : minor)[fifths + 7]
                    return "\(tonic) \(mode) (\(accidentals.lowercased()))"
                }
            }
            return "\(mode.capitalized) (\(accidentals.lowercased()))"
        }
        let steps = key.elements(forName: "key-step").compactMap(\.stringValue)
        let alterations = key.elements(forName: "key-alter").compactMap(\.stringValue)
        guard !steps.isEmpty, steps.count == alterations.count else { return nil }
        let symbols = ["-2": "𝄫", "-1": "♭", "0": "♮", "1": "♯", "2": "𝄪"]
        return zip(steps, alterations).map { step, alter in
            "\(step)\(symbols[alter] ?? " (\(alter) semitones)")"
        }.joined(separator: ", ")
    }

    private static func timeText(_ time: XMLElement) -> String? {
        if time.child("senza-misura") != nil { return "Free time" }
        let beats = time.elements(forName: "beats").compactMap(\.stringValue)
        let units = time.elements(forName: "beat-type").compactMap(\.stringValue)
        let ratio = zip(beats, units).map { numerator, unit in
            let display = numerator.contains("+") ? "(\(numerator))" : numerator
            return "\(display)/\(unit)"
        }.joined(separator: " + ")
        switch time.attributeText("symbol") {
        case "common": return "\(ratio.isEmpty ? "4/4" : ratio) (common time)"
        case "cut": return "\(ratio.isEmpty ? "2/2" : ratio) (cut time)"
        default: return ratio.isEmpty ? nil : ratio
        }
    }
}
