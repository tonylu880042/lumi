import Foundation

/// Pure-Swift PCM16 mono audio utilities for trimming silence, calibrating
/// loudness to match bundled Leda clips, concatenating prefix + pause + suffix
/// gaplessly, and encoding canonical RIFF WAVE files.
enum PersonalizedGreetingAudioProcessor {
    static let defaultPauseMilliseconds = 180
    static let defaultTargetRMSdBFS: Double = -18.0
    static let defaultPeakCeilingdBFS: Double = -1.5

    /// Trims leading and trailing near-silence while keeping natural breath
    /// margins so concatenated phrases never feel abruptly clipped or sluggish.
    static func trimSilence(
        buffer: RecordedVoicePCMBuffer,
        thresholdDBFS: Double = -46.0,
        leadMarginMs: Int = 40,
        tailMarginMs: Int = 60
    ) -> RecordedVoicePCMBuffer {
        guard buffer.sampleRate > 0, !buffer.samples.isEmpty else {
            return buffer
        }
        let thresholdLinear = Int32((pow(10.0, thresholdDBFS / 20.0) * 32_767.0).rounded())
        var firstActive: Int?
        var lastActive: Int?
        for (index, sample) in buffer.samples.enumerated() {
            if abs(Int32(sample)) >= thresholdLinear {
                if firstActive == nil { firstActive = index }
                lastActive = index
            }
        }
        guard let startIdx = firstActive, let endIdx = lastActive else {
            return buffer
        }

        let leadSamples = Int((Double(buffer.sampleRate) * Double(max(0, leadMarginMs)) / 1_000.0).rounded())
        let tailSamples = Int((Double(buffer.sampleRate) * Double(max(0, tailMarginMs)) / 1_000.0).rounded())
        let clampedStart = max(0, startIdx - leadSamples)
        let clampedEnd = min(buffer.samples.count - 1, endIdx + tailSamples)
        return RecordedVoicePCMBuffer(
            sampleRate: buffer.sampleRate,
            samples: Array(buffer.samples[clampedStart ... clampedEnd])
        )
    }

    /// Normalizes RMS loudness toward the target dBFS while enforcing a strict
    /// peak ceiling so cached clips blend seamlessly with offline-calibrated clips.
    static func normalizeLoudness(
        buffer: RecordedVoicePCMBuffer,
        targetRMSdBFS: Double = defaultTargetRMSdBFS,
        peakCeilingdBFS: Double = defaultPeakCeilingdBFS
    ) -> RecordedVoicePCMBuffer {
        guard !buffer.samples.isEmpty else { return buffer }

        var sumSquares: Double = 0
        var peak: Int32 = 0
        for sample in buffer.samples {
            let value = Double(sample) / 32_768.0
            sumSquares += value * value
            let magnitude = abs(Int32(sample))
            if magnitude > peak { peak = magnitude }
        }
        guard peak > 0 else { return buffer }

        let rms = sqrt(sumSquares / Double(buffer.samples.count))
        guard rms > 1e-6 else { return buffer }

        let targetRMS = pow(10.0, targetRMSdBFS / 20.0)
        let desiredGain = targetRMS / rms
        let peakCeilingLinear = pow(10.0, peakCeilingdBFS / 20.0) * 32_767.0
        let maxGainBeforeCeiling = peakCeilingLinear / Double(peak)
        let gain = min(desiredGain, maxGainBeforeCeiling, 12.0)

        let scaled = buffer.samples.map { sample -> Int16 in
            let value = (Double(sample) * gain).rounded()
            return Int16(clamping: Int32(value))
        }
        return RecordedVoicePCMBuffer(sampleRate: buffer.sampleRate, samples: scaled)
    }

    /// Concatenates one or more mono PCM16 buffers with an exact silence pause
    /// between adjacent clips, resampling subsequent clips to the first buffer's
    /// sample rate if needed.
    static func concatenate(
        buffers: [RecordedVoicePCMBuffer],
        pauseMilliseconds: Int = defaultPauseMilliseconds
    ) -> RecordedVoicePCMBuffer {
        let nonEmpty = buffers.filter { $0.sampleRate > 0 && !$0.samples.isEmpty }
        guard let first = nonEmpty.first else {
            return RecordedVoicePCMBuffer(sampleRate: 24_000, samples: [])
        }
        if nonEmpty.count == 1 {
            return first
        }

        let targetRate = first.sampleRate
        let pauseFrames = max(0, Int((Double(targetRate) * Double(max(0, pauseMilliseconds)) / 1_000.0).rounded()))
        let pauseSilence = [Int16](repeating: 0, count: pauseFrames)

        var combined: [Int16] = []
        let estimatedCount = nonEmpty.reduce(0) { $0 + $1.samples.count } + pauseFrames * (nonEmpty.count - 1)
        combined.reserveCapacity(estimatedCount)

        for (index, buffer) in nonEmpty.enumerated() {
            if index > 0 && pauseFrames > 0 {
                combined.append(contentsOf: pauseSilence)
            }
            if buffer.sampleRate == targetRate {
                combined.append(contentsOf: buffer.samples)
            } else {
                combined.append(contentsOf: buffer.resampled(to: Double(targetRate)))
            }
        }
        return RecordedVoicePCMBuffer(sampleRate: targetRate, samples: combined)
    }

    /// Encodes a mono 16-bit PCM buffer into a canonical RIFF WAVE container.
    static func encodeWAV(buffer: RecordedVoicePCMBuffer) -> Data {
        let sampleRate = UInt32(max(8_000, buffer.sampleRate))
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataByteCount = UInt32(buffer.samples.count * MemoryLayout<Int16>.size)
        let riffChunkSize = UInt32(36) + dataByteCount

        var data = Data()
        data.reserveCapacity(44 + Int(dataByteCount))
        data.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(riffChunkSize, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(16, to: &data)
        appendUInt16LE(1, to: &data) // PCM
        appendUInt16LE(channels, to: &data)
        appendUInt32LE(sampleRate, to: &data)
        appendUInt32LE(byteRate, to: &data)
        appendUInt16LE(blockAlign, to: &data)
        appendUInt16LE(bitsPerSample, to: &data)
        data.append(contentsOf: "data".utf8)
        appendUInt32LE(dataByteCount, to: &data)

        for sample in buffer.samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Generates a pleasant, soft two-tone 24 kHz mono PCM16 bell chime
    /// (C6 -> E6) completely offline for trial-day coach notification taps.
    static func generateCoachNotifyChimeWAV(sampleRate: Int = 24_000) -> Data {
        let notes: [(freq: Double, durationSec: Double, startSec: Double)] = [
            (1046.50, 0.24, 0.0),   // C6
            (1318.51, 0.36, 0.14),  // E6
        ]
        let totalSamples = Int(Double(sampleRate) * 0.54)
        var samples = [Int16](repeating: 0, count: totalSamples)

        for i in 0 ..< totalSamples {
            let t = Double(i) / Double(sampleRate)
            var mixed: Double = 0
            for note in notes {
                let localT = t - note.startSec
                guard localT >= 0, localT <= note.durationSec else { continue }
                let attack = min(1.0, localT / 0.012)
                let decay = exp(-localT * 7.5)
                let envelope = attack * decay
                let fundamental = sin(2.0 * .pi * note.freq * localT)
                let overtone = 0.22 * sin(2.0 * .pi * note.freq * 2.0 * localT)
                mixed += envelope * (fundamental + overtone) * 0.38
            }
            let clamped = max(-0.92, min(0.92, mixed))
            samples[i] = Int16((clamped * 32_767.0).rounded())
        }

        return encodeWAV(
            buffer: RecordedVoicePCMBuffer(sampleRate: sampleRate, samples: samples)
        )
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
