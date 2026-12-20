import Foundation

enum Synth {
    static let sampleRate = 32_000
    static let maximumDuration = 1_800.0

    static func wave(part: Part, bpm: Double) throws -> Data {
        guard bpm.isFinite, bpm > 0 else { throw PlayerError("Enter a positive quarter-note BPM.") }
        let secondsPerBeat = 60 / bpm
        let duration = part.beats * secondsPerBeat
        guard duration.isFinite, duration > 0, duration <= maximumDuration else {
            throw PlayerError("Choose a tempo that keeps playback within 30 minutes.")
        }
        let count = max(1, Int(ceil(duration * Double(sampleRate))))
        var amplitudes = [Float](repeating: 0, count: count)
        for (index, note) in part.notes.enumerated() {
            if index.isMultiple(of: 32) { try Task.checkCancellation() }
            let first = Int((note.beat * secondsPerBeat * Double(sampleRate)).rounded())
            let last = min(count, Int((note.end * secondsPerBeat * Double(sampleRate)).rounded()))
            if first >= last { continue }
            let frames = last - first
            let attack = Double(max(1, min(sampleRate / 45, frames / 4)))
            let release = Double(max(1, min(sampleRate / 28, frames / 3)))
            let phaseStep = 2 * Double.pi * note.frequency / Double(sampleRate)
            let harmonics = [0.68, 0.17, 0.09, 0.04, 0.02].enumerated().filter {
                Double($0.offset + 1) * note.frequency < Double(sampleRate) / 2
            }
            for frame in 0..<frames {
                if frame.isMultiple(of: sampleRate) { try Task.checkCancellation() }
                let phase = phaseStep * Double(frame)
                var tone = 0.0
                for (harmonic, volume) in harmonics { tone += volume * sin(Double(harmonic + 1) * phase) }
                let envelope = min(1, Double(frame) / attack, Double(frames - 1 - frame) / release)
                amplitudes[first + frame] += Float(tone * envelope)
            }
        }
        let peak = amplitudes.reduce(Float(1)) { max($0, abs($1)) }
        try Task.checkCancellation()
        let pcm = amplitudes.map { Int16(($0 * (24_000 / peak)).rounded()).littleEndian }
        var data = Data()
        data.reserveCapacity(44 + count * 2)
        func tag(_ text: String) { data.append(contentsOf: text.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        tag("RIFF")
        number(UInt32(36 + count * 2))
        tag("WAVE")
        tag("fmt ")
        number(UInt32(16))
        number(UInt16(1))
        number(UInt16(1))
        number(UInt32(sampleRate))
        number(UInt32(sampleRate * 2))
        number(UInt16(2))
        number(UInt16(16))
        tag("data")
        number(UInt32(count * 2))
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
