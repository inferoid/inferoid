import Foundation
import XCTest
@testable import InferoidNotesKit

/// The splitter must keep speech on quiet recordings and on long loud ones (12-03: AMI meetings lost 45-75% of words).
final class SpeechDetectorTests: XCTestCase {
    /// `seconds` of 16 kHz audio: a tone at `amplitude` while `talking(t)` is true, else low noise at `noise`.
    static func audio(seconds: Int, amplitude: Float, noise: Float, talking: (Double) -> Bool) -> [Float] {
        var out = [Float](repeating: 0, count: seconds * Segmenter.rate)
        var seed: UInt32 = 12345
        for i in out.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let n = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 2 * noise
            let t = Double(i) / Double(Segmenter.rate)
            out[i] = talking(t) ? amplitude * sin(Float(t) * 2 * .pi * 220) + n : n
        }
        return out
    }

    /// Seconds of audio that ended up inside an utterance, within [from, to).
    static func kept(_ samples: [Float], from: Double = 0, to: Double = .infinity) -> Double {
        var spans: [(Double, Double)] = []
        let seg = Segmenter { _, a, b in spans.append((a, b)) }
        var k = 0
        while k < samples.count { let n = min(1600, samples.count - k); seg.push(Array(samples[k ..< k + n])); k += n }
        seg.flush()
        return spans.reduce(0) { $0 + max(0, min($1.1, to) - max($1.0, from)) }
    }

    // 4 s of talk, 1 s pause, repeated: 80% of the time is speech.
    static let turns: (Double) -> Bool = { $0.truncatingRemainder(dividingBy: 5) < 4 }

    func testQuietRecordingIsKept() {
        // Speech around -55 dBFS over a -80 dBFS floor: under the old fixed 0.006 floor, so it was all dropped.
        let a = Self.audio(seconds: 120, amplitude: 0.0025, noise: 0.0001, talking: Self.turns)
        XCTAssertGreaterThan(Self.kept(a), 0.9 * 120 * 0.8)
    }

    func testLongLoudMeetingKeepsSpeechToTheEnd() {
        // Noisy room (0.008) and two speakers (peaks 0.03 and 0.015) whose loudness rises and falls with syllables.
        // The old rule fed quiet syllables into its background estimate until it kept ~1% of the speech.
        var a = [Float](repeating: 0, count: 20 * 60 * Segmenter.rate)
        var seed: UInt32 = 12345
        for i in a.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 2 * 0.008
            let t = Double(i) / Double(Segmenter.rate)
            let talking = t.truncatingRemainder(dividingBy: 6) < 5.5
            let peak: Float = Int(t / 6) % 2 == 0 ? 0.03 : 0.015
            let envelope = Float(0.2 + 0.8 * abs(sin(t * 2 * .pi * 3)))
            a[i] = (talking ? peak * envelope * sin(Float(t) * 2 * .pi * 220) : 0) + noise
        }
        let talkInLastFive = 5.0 * 60 * 5.5 / 6
        XCTAssertGreaterThan(Self.kept(a, from: 15 * 60, to: 20 * 60), 0.4 * talkInLastFive)
    }

    func testSteadyNoiseIsNotSpeech() {
        let a = Self.audio(seconds: 60, amplitude: 0, noise: 0.0005, talking: { _ in false })
        XCTAssertLessThan(Self.kept(a), 2)
    }
}
