import AppKit
import AVFoundation
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private enum AppArtwork {
    static let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }
}

private final class CelloPlayerDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = AppArtwork.icon {
            NSApplication.shared.applicationIconImage = icon
        }
    }
}

@main
struct CelloPlayerApp: App {
    @NSApplicationDelegateAdaptor(CelloPlayerDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            PlayerView()
                .frame(minWidth: 760, minHeight: 520)
        }
        .defaultSize(width: 1040, height: 730)
    }
}

private enum TranscriptionPage: String, CaseIterable {
    case score = "Score"
    case notes = "Notes"
}

private struct EventSelection: Identifiable {
    let id = UUID()
    let movement: Int
    let part: String
    let location: EventLocation
    let event: EditableEvent
}

struct PlayerView: View {
    @AppStorage("audiverisAppPath") private var audiverisAppPath = ""
    @State private var source: URL?
    @State private var movements = [Movement]()
    @State private var eventSelection: EventSelection?
    @State private var notationRevision = 0
    @State private var previousScores = [Int: Score]()
    @State private var savedScores = [Int: Data]()
    @State private var savedPDF: PDFSignature?
    @State private var pdfSaveWarning: String?
    @State private var movementID = 0
    @State private var partID = ""
    @State private var transcriptionPage: TranscriptionPage = .score
    @State private var bpm = "90"
    @State private var player: AVAudioPlayer?
    @State private var currentTime = 0.0
    @State private var followsPosition = false
    @State private var isPlaying = false
    @State private var isLoading = false
    @State private var isRendering = false
    @State private var render: Task<Data, Error>?
    @State private var error: String?
    private let timer = Timer.publish(every: 0.035, on: .main, in: .common).autoconnect()

    private var movement: Movement? { movements.first { $0.id == movementID } }
    private var part: Part? { movement?.score.parts.first { $0.id == partID } }
    private var hasUnsavedEdits: Bool {
        movements.contains { isUnsaved($0) }
    }

    private func isUnsaved(_ movement: Movement) -> Bool {
        savedScores[movement.id] != movement.score.musicXML
    }
    private var tempo: Double? {
        let raw = bpm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(raw.replacingOccurrences(of: ",", with: ".")), value.isFinite, value > 0 else { return nil }
        return value
    }
    private var engine: URL? { Recognition.installedEngine(override: audiverisAppPath) }
    private var highlightedMeasure: Int? {
        guard followsPosition, let tempo else { return nil }
        let position = currentTime + 0.5 / Double(Synth.sampleRate)
        return part?.measureID(at: position * (tempo / 60))
    }

    private var pdfHighlight: ScoreMeasure? {
        highlightedMeasure.map { ScoreMeasure(movement: movementID, measure: $0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let source {
                HSplitView {
                    if source.pathExtension.lowercased() == "pdf" {
                        ScorePDF(url: source, movements: movements, currentMovement: movementID,
                                 currentPart: part, highlight: pdfHighlight, play: playMeasure)
                            .id(source).frame(minWidth: 350)
                    }
                    transcription.frame(minWidth: 320, idealWidth: 380, maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 15) {
                    if let icon = AppArtwork.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 104, height: 104)
                            .accessibilityHidden(true)
                    }
                    Text("Open a cello score").font(.title2.bold())
                    Text("Choose a PDF or MusicXML file, then set a tempo and play.")
                        .foregroundStyle(.secondary)
                    Button("Open Score…", action: chooseScore).controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            transport
        }
        .onReceive(timer) { _ in
            guard let player, isPlaying else { return }
            currentTime = player.currentTime
            if !player.isPlaying {
                isPlaying = false
                currentTime = player.duration
                followsPosition = false
            }
        }
        .onChange(of: bpm) { _ in resetPlayback() }
        .sheet(item: $eventSelection) { selection in
            ScoreEventEditor(event: selection.event) { try apply($0, to: selection) }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Button(action: chooseScore) { Label("Open Score…", systemImage: "folder") }
                .keyboardShortcut("o", modifiers: .command).disabled(isLoading)
            if let source {
                Text(source.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if let movement {
                Menu {
                    Button("Undo Last Correction", action: undoCorrection)
                        .keyboardShortcut("z", modifiers: .command)
                        .disabled(previousScores[movement.id] == nil)
                    Button("Save Corrected MusicXML…", action: saveCorrectedScore)
                        .keyboardShortcut("s", modifiers: .command)
                } label: { Label("Corrections", systemImage: "pencil") }
                    .fixedSize()
            }
            Menu {
                Button("Choose Audiveris…", action: chooseEngine)
                if let url = URL(string: "https://github.com/Audiveris/audiveris/releases/latest") {
                    Link("Download Audiveris", destination: url)
                }
            } label: { Label("PDF Recognition", systemImage: "gearshape") }
                .fixedSize().disabled(isLoading)
        }.padding(14)
    }

    @ViewBuilder private var transcription: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading score…").font(.headline)
                Text("Recognition can take a minute for a multi-page PDF.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error, part == nil {
            VStack(alignment: .leading, spacing: 12) {
                Label("Couldn’t open score", systemImage: "exclamationmark.circle").font(.headline)
                Text(error).textSelection(.enabled)
                if engine == nil { Button("Choose Audiveris…", action: chooseEngine) }
                Button("Try Again") { if let source { open(source) } }
            }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let movement, let part {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Transcription").font(.headline)
                    Spacer()
                    Picker("Transcription", selection: $transcriptionPage) {
                        ForEach(TranscriptionPage.allCases, id: \.self) { page in
                            Text(page.rawValue).tag(page)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                if movements.count > 1 {
                    Picker("Movement", selection: Binding(get: { movementID }, set: changeMovement)) {
                        ForEach(movements) { Text($0.name).tag($0.id) }
                    }
                }
                if movement.score.parts.count > 1 {
                    Picker("Part", selection: Binding(get: { partID }, set: changePart)) {
                        ForEach(movement.score.parts) { Text($0.name).tag($0.id) }
                    }
                }
                Text(transcriptionPage == .score
                     ? "Click or tap a measure to play. Right-click or hold to edit the nearest note or rest."
                     : "Click a measure to play from there.")
                    .font(.callout).foregroundStyle(.secondary)
                signatureSummary(part)
                if let pdfSaveWarning {
                    Label(pdfSaveWarning, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(part.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if transcriptionPage == .score {
                    EngravedScoreView(part: part, revision: notationRevision, highlight: highlightedMeasure,
                                      editEvent: selectEvent) { index in
                        playMeasure(ScoreMeasure(movement: movement.id, measure: index))
                    }
                    .id("\(movement.id):\(part.id)")
                    .frame(minHeight: 150, maxHeight: .infinity)
                } else {
                    notesList(part: part, movement: movement.id)
                }
            }.padding(14)
        }
    }

    @ViewBuilder private func signatureSummary(_ part: Part) -> some View {
        if let first = part.measures.first {
            let selected = highlightedMeasure.flatMap { id in part.measures.indices.contains(id) ? part.measures[id] : nil } ?? first
            VStack(alignment: .leading, spacing: 4) {
                Text("Measure \(selected.number)").font(.caption.bold())
                Text("Key: \(selected.signatures.key)")
                Text("Time: \(selected.signatures.time)")
            }
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func notesList(part: Part, movement: Int) -> some View {
        ScrollViewReader { scroll in
            List(part.measures) { measure in
                let highlighted = measure.id == highlightedMeasure
                Button {
                    playMeasure(ScoreMeasure(movement: movement, measure: measure.id))
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: highlighted && isPlaying ? "speaker.wave.2.fill" : "play.circle")
                                .accessibilityHidden(true)
                            Text("Measure \(measure.number)").fontWeight(.medium)
                            Spacer()
                            Text(measure.clef).foregroundStyle(.secondary)
                        }.font(.callout)
                        Text(measure.pitches).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Text("Key: \(measure.signatures.key)   •   Time: \(measure.signatures.time)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!measure.isPlayable || tempo == nil)
                .help("Play from measure \(measure.number)")
                .accessibilityLabel("Play from measure \(measure.number)")
                .accessibilityValue(highlighted ? (isPlaying ? "Playing" : "Current position") : "")
                .listRowBackground(highlighted ? Color.accentColor.opacity(0.24) : Color.clear)
                .id(measure.id)
            }
            .listStyle(.plain)
            .onChange(of: highlightedMeasure) { id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error, part != nil {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Text("Quarter-note BPM")
                TextField("BPM", text: $bpm).frame(width: 62).multilineTextAlignment(.trailing)
                    .onSubmit { togglePlay() }
                Button(action: togglePlay) {
                    Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                        .frame(minWidth: 61)
                }.buttonStyle(.borderedProminent)
                    .disabled((part?.beats ?? 0) <= 0 || tempo == nil || isLoading || isRendering)
                Button(action: stop) { Label("Stop", systemImage: "stop.fill").labelStyle(.iconOnly) }
                    .accessibilityLabel("Stop").disabled(player == nil && !isRendering)
                if isRendering { ProgressView().controlSize(.small).help("Preparing audio") }
                Slider(value: Binding(get: { currentTime }, set: seek), in: 0...max(0.01, player?.duration ?? 0))
                    .accessibilityLabel("Playback position").disabled(player == nil)
                Text("\(clock(currentTime)) / \(clock(player?.duration ?? 0))")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }.padding(14)
    }

    private func chooseScore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .xml, UTType(filenameExtension: "musicxml") ?? .xml]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    private func chooseEngine() {
        let panel = NSOpenPanel()
        panel.prompt = "Choose Audiveris"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url {
            guard Recognition.executable(in: url) != nil else {
                error = "Choose Audiveris.app, which contains the PDF recognition executable."
                return
            }
            audiverisAppPath = url.path
            if let source, part == nil { open(source) }
        }
    }

    private func open(_ url: URL) {
        if hasUnsavedEdits {
            let alert = NSAlert()
            alert.messageText = "Discard unsaved score corrections?"
            alert.informativeText = "Use Corrections → Save Corrected MusicXML to keep your changes."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Discard Corrections")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        resetPlayback()
        previousScores = [:]
        savedScores = [:]
        savedPDF = nil
        pdfSaveWarning = nil
        source = url
        movements = []
        transcriptionPage = .score
        partID = ""
        error = nil
        isLoading = true
        let engine = engine
        Task {
            defer { isLoading = false }
            do {
                let opened = try await Task.detached(priority: .userInitiated) { try Recognition.open(url, using: engine) }.value
                movements = opened.movements
                savedPDF = opened.savedPDF
                pdfSaveWarning = opened.saveWarning
                savedScores = Dictionary(uniqueKeysWithValues: opened.movements.map { ($0.id, $0.score.musicXML) })
                if let first = opened.movements.first {
                    movementID = first.id
                    selectPart(in: first)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func selectPart(in movement: Movement) {
        partID = (movement.score.parts.first { $0.name.localizedCaseInsensitiveContains("cello") }
            ?? movement.score.parts.first { !$0.notes.isEmpty }
            ?? movement.score.parts.first)?.id ?? ""
    }

    private func changeMovement(_ id: Int) {
        guard id != movementID, let next = movements.first(where: { $0.id == id }) else { return }
        resetPlayback()
        movementID = id
        selectPart(in: next)
    }

    private func changePart(_ id: String) {
        guard id != partID else { return }
        resetPlayback()
        partID = id
    }

    private func selectEvent(_ location: EventLocation) {
        guard let movement, let part else { return }
        do {
            let event = try movement.score.event(in: part.id, at: location)
            if isPlaying { togglePlay() }
            if isRendering { stop() }
            eventSelection = EventSelection(movement: movement.id, part: part.id,
                                            location: location, event: event)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ edit: EventEdit, to selection: EventSelection) throws {
        guard let movement, movement.id == selection.movement, partID == selection.part else {
            throw PlayerError("The selected part changed. Select the symbol again to edit it.")
        }
        let revised = try movement.score.editing(edit, in: partID, at: selection.location)
        guard revised.musicXML != movement.score.musicXML else { return }
        try savePDFCorrection(revised, replacing: movement)
        previousScores[movement.id] = movement.score
        install(revised, for: movement, auditionFrom: selection.location.measure)
    }

    private func savePDFCorrection(_ score: Score, replacing movement: Movement) throws {
        guard let savedPDF else { return }
        do {
            try PDFScoreStore.local.saveCorrection(score, replacing: movement.score, for: movement.id, signature: savedPDF)
            savedScores[movement.id] = score.musicXML
        } catch {
            throw PlayerError("Couldn’t save the PDF correction. \(error.localizedDescription)")
        }
    }

    private func install(_ score: Score, for movement: Movement, auditionFrom measure: Int?) {
        guard let index = movements.firstIndex(where: { $0.id == movement.id }) else { return }
        resetPlayback()
        movements[index] = Movement(id: movement.id, name: movement.name, score: score,
                                    measureRegions: movement.measureRegions)
        notationRevision += 1
        if let measure, let tempo, let beat = part?.startBeat(forMeasure: measure) {
            let time = beat * (60 / tempo)
            if time.isFinite, time <= Synth.maximumDuration { seek(time) }
        }
    }

    private func undoCorrection() {
        guard let movement, let previous = previousScores[movement.id] else { return }
        do {
            try savePDFCorrection(previous, replacing: movement)
            previousScores.removeValue(forKey: movement.id)
            install(previous, for: movement, auditionFrom: highlightedMeasure)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveCorrectedScore() {
        guard let movement else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "musicxml") ?? .xml]
        panel.nameFieldStringValue = "\(movement.name) - corrected.musicxml"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try movement.score.musicXML.write(to: destination, options: .atomic)
            savedScores[movement.id] = movement.score.musicXML
            error = nil
        } catch {
            self.error = "Couldn’t save the corrected score. \(error.localizedDescription)"
        }
    }

    private func playMeasure(_ target: ScoreMeasure) {
        guard let tempo, !isLoading else { return }
        changeMovement(target.movement)
        guard let start = part?.startBeat(forMeasure: target.measure) else { return }
        let time = start * (60 / tempo)
        guard time.isFinite, time <= Synth.maximumDuration else {
            error = "Choose a tempo that keeps playback within 30 minutes."
            return
        }
        seek(time)
        playFromCurrentPosition()
    }

    private func togglePlay() {
        if let player, player.isPlaying {
            player.pause()
            currentTime = player.currentTime
            isPlaying = false
            return
        }
        if let player, currentTime >= player.duration { seek(0) }
        playFromCurrentPosition()
    }

    private func playFromCurrentPosition() {
        guard let part, part.beats > 0, let tempo, !isLoading, !isRendering else { return }
        followsPosition = true
        if let player {
            start(player)
            return
        }
        error = nil
        isRendering = true
        let work = Task.detached(priority: .userInitiated) { try Synth.wave(part: part, bpm: tempo) }
        render = work
        Task {
            do {
                let data = try await work.value
                guard !work.isCancelled else { return }
                let audio = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
                audio.currentTime = currentTime
                player = audio
                start(audio)
            } catch {
                guard !work.isCancelled else { return }
                self.error = error.localizedDescription
                followsPosition = false
            }
            isRendering = false
            render = nil
        }
    }

    private func start(_ player: AVAudioPlayer) {
        isPlaying = player.play()
        if !isPlaying {
            error = "Couldn’t start audio playback."
            followsPosition = false
        }
    }

    private func seek(_ time: Double) {
        player?.currentTime = time
        currentTime = time
        followsPosition = true
    }

    private func stop() {
        render?.cancel()
        render = nil
        isRendering = false
        player?.stop()
        seek(0)
        isPlaying = false
        followsPosition = false
    }

    private func resetPlayback() {
        stop()
        player = nil
        error = nil
    }

    private func clock(_ time: Double) -> String {
        let seconds = Int(time)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
