import CryptoKit
import Darwin
import Foundation

struct PDFSignature: Equatable {
    let value: String

    init(url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 1_048_576), !block.isEmpty {
            hash.update(data: block)
        }
        value = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct PDFScoreStore {
    static let local = PDFScoreStore()
    private static let version = 1
    private let directoryOverride: URL?

    init(directory: URL? = nil) { directoryOverride = directory }

    func load(_ signature: PDFSignature, source: URL) throws -> [Movement]? {
        try read(signature, in: directory())?.movements(for: source)
    }

    /// Returns a concurrently saved score if another window finished scanning first.
    func saveScan(_ movements: [Movement], signature: PDFSignature, source: URL) throws -> [Movement]? {
        try withWriteLock { folder in
            if let existing = try read(signature, in: folder) {
                return try existing.movements(for: source)
            }
            let records = movements.map { movement in
                StoredMovement(id: movement.id, name: movement.name, recognition: movement.score.musicXML,
                               correction: nil, regions: movement.measureRegions)
            }
            try write(StoredPDF(version: Self.version, signature: signature.value, scores: records),
                      signature: signature, in: folder)
            return nil
        }
    }

    func saveCorrection(_ updated: Score, replacing previous: Score, for movementID: Int,
                        signature: PDFSignature) throws {
        try withWriteLock { folder in
            guard var file = try read(signature, in: folder),
                  let index = file.scores.firstIndex(where: { $0.id == movementID }) else {
                throw PlayerError("The saved PDF score is missing. Reopen the PDF before editing it again.")
            }
            let stored = file.scores[index]
            guard stored.effectiveXML == previous.musicXML else {
                throw PlayerError("This movement has newer saved corrections. Reopen the PDF to load them before editing again.")
            }
            file.scores[index].correction = updated.musicXML == stored.recognition ? nil : updated.musicXML
            try write(file, signature: signature, in: folder)
        }
    }

    private func directory() throws -> URL {
        if let directoryOverride { return directoryOverride }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw PlayerError("The user’s Application Support folder is unavailable.")
        }
        return support.appendingPathComponent("CelloPlayer/PDF Scores", isDirectory: true)
    }

    private func url(for signature: PDFSignature, in folder: URL) -> URL {
        folder.appendingPathComponent(signature.value).appendingPathExtension("json")
    }

    private func read(_ signature: PDFSignature, in folder: URL) throws -> StoredPDF? {
        let data: Data
        do {
            data = try Data(contentsOf: url(for: signature, in: folder))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let file = try JSONDecoder().decode(StoredPDF.self, from: data)
        guard file.version == Self.version, file.signature == signature.value, !file.scores.isEmpty,
              Set(file.scores.map(\.id)).count == file.scores.count else {
            throw PlayerError("The saved PDF score is invalid or uses an unsupported format.")
        }
        return file
    }

    private func write(_ file: StoredPDF, signature: PDFSignature, in folder: URL) throws {
        let data = try JSONEncoder().encode(file)
        try data.write(to: url(for: signature, in: folder), options: .atomic)
    }

    // Lock the directory's writer operations, including across separate running app instances.
    // Readers can use the last complete file while a replacement is being written.
    private func withWriteLock<T>(_ operation: (URL) throws -> T) throws -> T {
        let folder = try directory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = folder.appendingPathComponent(".lock")
        let descriptor = Darwin.open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        return try operation(folder)
    }

    private struct StoredPDF: Codable {
        let version: Int
        let signature: String
        var scores: [StoredMovement]

        func movements(for source: URL) throws -> [Movement] {
            try scores.map { saved in
                Movement(id: saved.id, name: scores.count == 1 ? source.deletingPathExtension().lastPathComponent : saved.name,
                         score: try Score(data: saved.effectiveXML), measureRegions: saved.regions)
            }
        }
    }

    private struct StoredMovement: Codable {
        let id: Int
        let name: String
        let recognition: Data
        var correction: Data?
        let regions: [PDFMeasureRegion?]

        var effectiveXML: Data { correction ?? recognition }
    }
}
