import Foundation
import Testing
@testable import LumiInfrastructure

@Suite("Voice acoustic environment telemetry")
struct VoiceAcousticTelemetryTests {
    @Test("computeRMS handles silence, constant PCM16LE amplitude, and empty data deterministically")
    func computesRMSDeterministically() {
        #expect(VoiceAcousticTelemetryTracker.computeRMS(Data()) == 0)
        #expect(VoiceAcousticTelemetryTracker.computeRMS(Data([0x01])) == 0)

        let silence = Self.makePCM16LE(repeating: 0, count: 640)
        #expect(VoiceAcousticTelemetryTracker.computeRMS(silence) == 0)

        let constant = Self.makePCM16LE(repeating: 1_200, count: 640)
        #expect(abs(VoiceAcousticTelemetryTracker.computeRMS(constant) - 1_200.0) < 0.01)

        let negative = Self.makePCM16LE(repeating: -2_500, count: 640)
        #expect(abs(VoiceAcousticTelemetryTracker.computeRMS(negative) - 2_500.0) < 0.01)
    }

    @Test("tracker computes noise floor p20, median, p90, peak, and suppressed early-speech counts")
    func computesPercentilesAndSuppressedSpeechCounters() {
        var tracker = VoiceAcousticTelemetryTracker(speechThresholdRMS: 800.0)

        // 10 listening frames: 5 quiet ambient music frames + 5 close-range speech frames
        let listeningRMSValues: [Double] = [
            200, 300, 350, 400, 500,
            900, 1_500, 2_200, 3_000, 4_000,
        ]
        for rms in listeningRMSValues {
            tracker.recordListeningFrame(rms: rms)
        }

        // 3 frames during assistant output: 1 quiet, 2 visitor early-answer attempts
        tracker.recordSuppressedFrame(rms: 250)
        tracker.recordSuppressedFrame(rms: 1_800)
        tracker.recordSuppressedFrame(rms: 2_600)

        tracker.recordSpeechStarted()
        tracker.recordSpeechEnded()
        tracker.recordInterrupted()
        tracker.recordSilentTurn()

        let snapshot = tracker.snapshot()
        #expect(snapshot.listeningFrameCount == 10)
        #expect(snapshot.listeningAboveThresholdCount == 5)
        #expect(snapshot.noiseFloorP20RMS == 300)
        #expect(snapshot.medianRMS == 500 || snapshot.medianRMS == 900)
        #expect(snapshot.p90RMS == 3_000 || snapshot.p90RMS == 4_000)
        #expect(snapshot.peakRMS == 4_000)
        #expect(snapshot.suppressedFrameCount == 3)
        #expect(snapshot.suppressedAboveThresholdCount == 2)
        #expect(snapshot.suppressedPeakRMS == 2_600)
        #expect(snapshot.speechStartCount == 1)
        #expect(snapshot.speechEndCount == 1)
        #expect(snapshot.interruptedCount == 1)
        #expect(snapshot.silentTurnCount == 1)

        let formatted = snapshot.formattedLogLine
        #expect(formatted.contains("listeningFrames=10"))
        #expect(formatted.contains("noiseFloorP20=300"))
        #expect(formatted.contains("peakRMS=4000"))
        #expect(formatted.contains("suppressedFrames=3"))
        #expect(formatted.contains("suppressedAboveThresh=2"))
        #expect(formatted.contains("suppressedPeakRMS=2600"))
        #expect(formatted.contains("speechStarts=1"))
        #expect(formatted.contains("speechEnds=1"))
        #expect(formatted.contains("interrupts=1"))
        #expect(formatted.contains("silentTurns=1"))
    }

    @Test("tracker caps stored RMS samples to keep memory bounded across long sessions")
    func capsStoredRMSSamples() {
        var tracker = VoiceAcousticTelemetryTracker(
            speechThresholdRMS: 800.0,
            maxRetainedSamples: 100
        )
        for index in 0 ..< 500 {
            tracker.recordListeningFrame(rms: Double(index * 10))
        }
        let snapshot = tracker.snapshot()
        #expect(snapshot.listeningFrameCount == 500)
        #expect(snapshot.peakRMS == 4_990)
        #expect(tracker.retainedSampleCount == 100)
    }

    private static func makePCM16LE(repeating sample: Int16, count: Int) -> Data {
        var data = Data(capacity: count * 2)
        var le = sample.littleEndian
        for _ in 0 ..< count {
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }
}
