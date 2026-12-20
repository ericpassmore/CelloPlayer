import SwiftUI

struct ScoreEventEditor: View {
    private enum Action: String, CaseIterable, Identifiable {
        case correct = "Correct", before = "Add Left", after = "Add Right"
        var id: Self { self }
    }

    let event: EditableEvent
    let apply: (EventEdit) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var action: Action = .correct
    @State private var isRest: Bool
    @State private var pitch: EditablePitch
    @State private var duration: NoteLength?
    @State private var dots = 0
    @State private var error: String?

    init(event: EditableEvent, apply: @escaping (EventEdit) throws -> Void) {
        self.event = event
        self.apply = apply
        _isRest = State(initialValue: event.pitch == nil)
        _pitch = State(initialValue: event.pitch ?? .middleC)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Measure \(event.measureNumber)").font(.title2.bold())
                Text("\(event.pitch?.label ?? "Rest") · \(event.durationBeats.formatted(.number.precision(.fractionLength(0...4)))) quarter-note beats")
                    .foregroundStyle(.secondary)
            }
            Picker("Action", selection: $action) {
                ForEach(Action.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: action) { next in
                error = nil
                if next == .correct {
                    isRest = event.pitch == nil
                    pitch = event.pitch ?? .middleC
                    duration = nil
                    dots = 0
                } else if duration == nil {
                    isRest = false
                    let suggested = NotatedLength.matching(event.durationBeats) ?? .quarter
                    duration = suggested.type
                    dots = suggested.dots
                }
            }

            Form {
                Picker("Symbol", selection: $isRest) {
                    Text("Note").tag(false)
                    if action != .correct || !event.isInChord { Text("Rest").tag(true) }
                }
                if !isRest {
                    Picker("Pitch", selection: $pitch.step) {
                        ForEach(PitchStep.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Accidental", selection: $pitch.alteration) {
                        Text("Double flat (𝄫)").tag(-2.0)
                        Text("Flat (♭)").tag(-1.0)
                        Text("Natural (♮)").tag(0.0)
                        Text("Sharp (♯)").tag(1.0)
                        Text("Double sharp (𝄪)").tag(2.0)
                        if let original = event.pitch?.alteration, ![-2.0, -1, 0, 1, 2].contains(original) {
                            Text("Original (\(original) semitones)").tag(original)
                        }
                    }
                    Stepper("Octave \(pitch.octave)", value: $pitch.octave, in: 0...9)
                }
                Picker("Length", selection: $duration) {
                    if action == .correct { Text("Keep original").tag(Optional<NoteLength>.none) }
                    ForEach(NoteLength.allCases) { Text($0.label).tag(Optional($0)) }
                }
                if duration != nil {
                    Picker("Augmentation", selection: $dots) {
                        Text("None").tag(0)
                        Text("Dotted").tag(1)
                        Text("Double dotted").tag(2)
                    }
                }
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            if action == .correct, event.isLastTimedEvent, event.pitch != nil {
                Text("Deleting this note leaves an editable rest in the measure.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if action == .correct {
                    Button("Delete", role: .destructive) { commit(.delete) }
                        .disabled(event.isLastTimedEvent && event.pitch == nil)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action == .correct ? "Apply Correction" : "Insert") {
                    let value = EventValue(pitch: isRest ? nil : pitch,
                                           length: duration.map { NotatedLength(type: $0, dots: dots) })
                    switch action {
                    case .correct: commit(.replace(value))
                    case .before: commit(.insert(value, .before))
                    case .after: commit(.insert(value, .after))
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 430)
    }

    private func commit(_ edit: EventEdit) {
        do {
            try apply(edit)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
