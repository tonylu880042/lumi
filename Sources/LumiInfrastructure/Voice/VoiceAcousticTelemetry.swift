import Foundation

/// Privacy-safe numeric acoustic summary for a single voice session.
/// Contains zero raw audio, zero transcripts, and zero member identity data.
struct VoiceAcousticTelemetrySnapshot: Equatable, Sendable {
    let listeningFrameCount: Int
    let listeningAboveThresholdCount: Int
    let noiseFloorP20RMS: Int
    let medianRMS: Int
    let p90RMS: Int
    let peakRMS: Int
    let suppressedFrameCount: Int
    let suppressedAboveThresholdCount: Int
    let suppressedPeakRMS: Int
    let speechStartCount: Int
    let speechEndCount: Int
    let interruptedCount: Int
    let silentTurnCount: Int

    var formattedLogLine: String {
        "acoustic summary: "
            + "listeningFrames=\(listeningFrameCount) "
            + "noiseFloorP20=\(noiseFloorP20RMS) "
            + "medianRMS=\(medianRMS) "
            + "p90RMS=\(p90RMS) "
            + "peakRMS=\(peakRMS) "
            + "aboveThreshFrames=\(listeningAboveThresholdCount) "
            + "suppressedFrames=\(suppressedFrameCount) "
            + "suppressedAboveThresh=\(suppressedAboveThresholdCount) "
            + "suppressedPeakRMS=\(suppressedPeakRMS) "
            + "speechStarts=\(speechStartCount) "
            + "speechEnds=\(speechEndCount) "
            + "interrupts=\(interruptedCount) "
            + "silentTurns=\(silentTurnCount)"
    }
}

/// Collects bounded, privacy-safe RMS & VAD statistics during one Gemini Live
/// voice session so store acoustics (ambient music floor vs close-range speech
/// and early-answer frequency) can be measured from exported OSLog diagnostics.
struct VoiceAcousticTelemetryTracker: Sendable {
    static let defaultSpeechThresholdRMS: Double = 800.0
    static let defaultMaxRetainedSamples = 1_000 // ~40s @ 40 ms frames

    private let speechThresholdRMS: Double
    private let maxRetainedSamples: Int

    private var retainedListeningRMS: [Int] = []
    private var nextOverwriteIndex = 0
    private var listeningFrameCount = 0
    private var listeningAboveThresholdCount = 0
    private var peakRMS = 0

    private var suppressedFrameCount = 0
    private var suppressedAboveThresholdCount = 0
    private var suppressedPeakRMS = 0

    private var speechStartCount = 0
    private var speechEndCount = 0
    private var interruptedCount = 0
    private var silentTurnCount = 0

    init(
        speechThresholdRMS: Double = Self.defaultSpeechThresholdRMS,
        maxRetainedSamples: Int = Self.defaultMaxRetainedSamples
    ) {
        self.speechThresholdRMS = speechThresholdRMS
        self.maxRetainedSamples = max(1, maxRetainedSamples)
    }

    var hasSamples: Bool {
        listeningFrameCount > 0
            || suppressedFrameCount > 0
            || speechStartCount > 0
            || interruptedCount > 0
            || silentTurnCount > 0
    }

    var retainedSampleCount: Int {
        retainedListeningRMS.count
    }

    static func computeRMS(_ pcm16kData: Data) -> Double {
        let count = pcm16kData.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        pcm16kData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0 ..< count {
                let s = Double(
                    Int16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                )
                sumSq += s * s
            }
        }
        return (sumSq / Double(count)).squareRoot()
    }

    mutating func recordListeningFrame(rms: Double) {
        let rounded = rms.isFinite && rms > 0 ? Int(rms.rounded()) : 0
        listeningFrameCount += 1
        if rms > speechThresholdRMS {
            listeningAboveThresholdCount += 1
        }
        if rounded > peakRMS {
            peakRMS = rounded
        }
        if retainedListeningRMS.count < maxRetainedSamples {
            retainedListeningRMS.append(rounded)
        } else {
            retainedListeningRMS[nextOverwriteIndex] = rounded
            nextOverwriteIndex = (nextOverwriteIndex + 1) % maxRetainedSamples
        }
    }

    mutating func recordSuppressedFrame(rms: Double) {
        let rounded = rms.isFinite && rms > 0 ? Int(rms.rounded()) : 0
        suppressedFrameCount += 1
        if rms > speechThresholdRMS {
            suppressedAboveThresholdCount += 1
        }
        if rounded > suppressedPeakRMS {
            suppressedPeakRMS = rounded
        }
    }

    mutating func recordSpeechStarted() {
        speechStartCount += 1
    }

    mutating func recordSpeechEnded() {
        speechEndCount += 1
    }

    mutating func recordInterrupted() {
        interruptedCount += 1
    }

    mutating func recordSilentTurn() {
        silentTurnCount += 1
    }

    func snapshot() -> VoiceAcousticTelemetrySnapshot {
        let sorted = retainedListeningRMS.sorted()
        return VoiceAcousticTelemetrySnapshot(
            listeningFrameCount: listeningFrameCount,
            listeningAboveThresholdCount: listeningAboveThresholdCount,
            noiseFloorP20RMS: Self.percentile(0.20, in: sorted),
            medianRMS: Self.percentile(0.50, in: sorted),
            p90RMS: Self.percentile(0.90, in: sorted),
            peakRMS: peakRMS,
            suppressedFrameCount: suppressedFrameCount,
            suppressedAboveThresholdCount: suppressedAboveThresholdCount,
            suppressedPeakRMS: suppressedPeakRMS,
            speechStartCount: speechStartCount,
            speechEndCount: speechEndCount,
            interruptedCount: interruptedCount,
            silentTurnCount: silentTurnCount
        )
    }

    private static func percentile(_ fraction: Double, in sorted: [Int]) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let rawIndex = Int((Double(sorted.count - 1) * fraction).rounded(.down))
        let clamped = min(sorted.count - 1, max(0, rawIndex))
        return sorted[clamped]
    }
}
