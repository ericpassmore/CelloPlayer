import CoreGraphics
import Foundation

struct Movement: Identifiable {
    let id: Int
    let name: String
    let score: Score
    let measureRegions: [PDFMeasureRegion?]
}

struct PDFMeasureRegion: Codable, Equatable {
    let pageIndex: Int
    let bounds: CGRect
}

struct OpenedScore {
    let movements: [Movement]
    let savedPDF: PDFSignature?
    let saveWarning: String?
}

enum Recognition {
    private static let executablePath = "Contents/MacOS/Audiveris"

    static func executable(in app: URL) -> URL? {
        let path = app.appendingPathComponent(executablePath)
        return FileManager.default.isExecutableFile(atPath: path.path) ? path : nil
    }

    static func installedEngine(override: String) -> URL? {
        let bundleFolder = Bundle.main.bundleURL.deletingLastPathComponent()
        let candidates = [
            override.isEmpty ? nil : URL(fileURLWithPath: override),
            URL(fileURLWithPath: "/Applications/Audiveris.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Audiveris.app"),
            bundleFolder.appendingPathComponent("Audiveris.app"),
            bundleFolder.deletingLastPathComponent().appendingPathComponent("work/engine/Audiveris/Audiveris.app")
        ]
        return candidates.compactMap { $0 }.compactMap(executable(in:)).first
    }

    static func open(_ url: URL, using engine: URL?, store: PDFScoreStore = .local) throws -> OpenedScore {
        guard url.pathExtension.lowercased() == "pdf" else {
            return OpenedScore(movements: try read(url, using: engine), savedPDF: nil, saveWarning: nil)
        }
        let signature = try PDFSignature(url: url)
        var savedScoreUnreadable = false
        do {
            if let cached = try store.load(signature, source: url) {
                return OpenedScore(movements: cached, savedPDF: signature, saveWarning: nil)
            }
        } catch {
            if engine == nil {
                throw PlayerError("The saved score couldn’t be read. Audiveris is needed to scan the PDF again.")
            }
            savedScoreUnreadable = true
        }

        let scanned = try read(url, using: engine, expectedPDF: signature)
        if savedScoreUnreadable {
            return OpenedScore(movements: scanned, savedPDF: nil, saveWarning:
                "The saved score couldn’t be read. This scan is open for this session. Use Save Corrected MusicXML to keep any edits.")
        }
        do {
            let saved = try store.saveScan(scanned, signature: signature, source: url)
            return OpenedScore(movements: saved ?? scanned, savedPDF: signature, saveWarning: nil)
        } catch {
            return OpenedScore(movements: scanned, savedPDF: nil, saveWarning:
                "The scan couldn’t be saved locally. Use Save Corrected MusicXML to keep any edits.")
        }
    }

    static func read(_ url: URL, using engine: URL?, expectedPDF: PDFSignature? = nil) throws -> [Movement] {
        if url.pathExtension.lowercased() != "pdf" {
            return [Movement(id: 0, name: url.deletingPathExtension().lastPathComponent, score: try Score(url: url), measureRegions: [])]
        }
        guard let engine else {
            throw PlayerError("Audiveris is needed to read PDFs. Install it or use Choose Audiveris to locate the app.")
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("CelloPlayer-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let localPDF = folder.appendingPathComponent("Score.pdf")
        try files.copyItem(at: url, to: localPDF)
        if let expectedPDF, try PDFSignature(url: localPDF) != expectedPDF {
            throw PlayerError("The PDF changed while it was opening. Try opening it again.")
        }
        let output = folder.appendingPathComponent("Export", isDirectory: true)
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("engine.log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }

        let process = Process()
        process.executableURL = engine
        process.arguments = ["-batch", "-transcribe", "-export",
            "-constant", "org.audiveris.omr.sheet.BookManager.useCompression=false",
            "-constant", "org.audiveris.omr.sheet.BookManager.useOpus=false",
            "-output", output.path, "--", localPDF.path]
        process.currentDirectoryURL = folder
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        process.waitUntilExit()
        let exported = try files.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .filter { ["xml", "musicxml"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard process.terminationStatus == 0, !exported.isEmpty else {
            let details = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let diagnostic = details.split(whereSeparator: \.isNewline).last {
                $0.contains("ERROR") || $0.contains("Exception") || $0.contains("WARN")
            }
            let suffix = diagnostic.map { "\n\n\($0.prefix(250))" } ?? ""
            throw PlayerError("Audiveris couldn’t produce a playable score from this PDF. Try a clean printed copy or import MusicXML.\(suffix)")
        }
        var layout = AudiverisMeasureLayout(archive: output.appendingPathComponent("Score.omr"))
        return try exported.enumerated().map { index, file in
            let name = exported.count == 1 ? url.deletingPathExtension().lastPathComponent : "Movement \(index + 1)"
            let score = try Score(url: file)
            return Movement(id: index, name: name, score: score, measureRegions: layout.regions(for: score))
        }
    }
}

// Audiveris exports each movement's source system IDs in MusicXML and the raster barlines in its book archive.
private struct AudiverisMeasureLayout {
    let archive: URL
    private var sheets = [Int: [Int: [PDFMeasureRegion?]]]()

    init(archive: URL) { self.archive = archive }

    mutating func regions(for score: Score) -> [PDFMeasureRegion?] {
        var result = [PDFMeasureRegion?]()
        for (sheet, systems) in score.sourceSystems.sorted(by: { $0.key < $1.key }) {
            if sheets[sheet] == nil { sheets[sheet] = (try? readSheet(sheet)) ?? [:] }
            for system in systems {
                guard let regions = sheets[sheet]?[system] else { return [] }
                result.append(contentsOf: regions)
            }
        }
        // The two formats use different conventions for printed measure numbers.
        // Only pair them by order when the counts agree.
        return score.parts.contains { $0.measures.count == result.count } ? result : []
    }

    private func readSheet(_ number: Int) throws -> [Int: [PDFMeasureRegion?]] {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", archive.path, "sheet#\(number)/sheet#\(number).xml"]
        let pipe = Pipe()
        unzip.standardOutput = pipe
        unzip.standardError = FileHandle.nullDevice
        try unzip.run()
        let contents = pipe.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { return [:] }
        let document = try XMLDocument(data: contents, options: [.nodeLoadExternalEntitiesNever])
        guard let sheet = document.rootElement(), let picture = sheet.child("picture"),
              let width = Double(picture.attributeText("width") ?? ""), width.isFinite, width > 0,
              let height = Double(picture.attributeText("height") ?? ""), height.isFinite, height > 0 else { return [:] }
        let interline = Double(sheet.child("scale")?.child("interline")?.attributeText("main") ?? "")
        var result = [Int: [PDFMeasureRegion?]]()
        for page in sheet.elements(forName: "page") {
            for system in page.elements(forName: "system") {
                guard let id = Int(system.attributeText("id") ?? "") else { continue }
                let points = try system.nodes(forXPath: "part/staff/lines/line/point").compactMap { $0 as? XMLElement }
                let ordinates = points.compactMap { Double($0.attributeText("y") ?? "") }.filter(\.isFinite)
                guard let top = ordinates.min(), let bottom = ordinates.max(), bottom > top else { continue }
                let padding = interline.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (bottom - top) / 4
                let low = max(0, top - padding)
                let high = min(height, bottom + padding)
                guard high > low else { continue }
                result[id] = system.elements(forName: "stack").map { stack in
                    guard let left = Double(stack.attributeText("left") ?? ""), left.isFinite,
                          let right = Double(stack.attributeText("right") ?? ""), right.isFinite,
                          min(width, right) > max(0, left) else { return nil }
                    let x = max(0, left)
                    return PDFMeasureRegion(pageIndex: number - 1, bounds: CGRect(
                        x: x / width, y: (height - high) / height,
                        width: (min(width, right) - x) / width, height: (high - low) / height))
                }
            }
        }
        return result
    }
}
